import Foundation
import GRDB

final class DatabaseManager: @unchecked Sendable {
    static let shared = DatabaseManager()

    private var dbPool: DatabasePool?
    private let historyLimitKey = "historyLimit"

    var historyLimit: Int {
        get { UserDefaults.standard.integer(forKey: historyLimitKey).clamped(to: 50...10_000, default: 500) }
        set { UserDefaults.standard.set(newValue, forKey: historyLimitKey) }
    }

    var databaseURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = support.appendingPathComponent("DittoMac")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("clips.db")
    }

    var databaseSize: String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: databaseURL.path),
              let size = attrs[.size] as? Int else { return "–" }
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    func setup(at url: URL? = nil) throws {
        var config = Configuration()
        config.prepareDatabase { db in
            // These PRAGMAs must run outside any transaction
            try db.execute(sql: "PRAGMA journal_mode=WAL")
            try db.execute(sql: "PRAGMA synchronous=NORMAL")
            try db.execute(sql: "PRAGMA auto_vacuum=INCREMENTAL")
            try db.execute(sql: "PRAGMA busy_timeout=5000")
            try db.execute(sql: "PRAGMA cache_size=-16000")
        }
        let targetURL = url ?? databaseURL
        let pool = try DatabasePool(path: targetURL.path, configuration: config)
        self.dbPool = pool

        var migrator = DatabaseMigrator()
        migrator.eraseDatabaseOnSchemaChange = false

        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS clips (
                    id              INTEGER PRIMARY KEY AUTOINCREMENT,
                    contentType     TEXT NOT NULL,
                    content         TEXT NOT NULL,
                    contentRTF      BLOB,
                    contentImage    BLOB,
                    contentFiles    TEXT,
                    sourceApp       TEXT,
                    sourceAppName   TEXT,
                    createdAt       DATETIME NOT NULL,
                    lastPastedAt    DATETIME,
                    pasteCount      INTEGER NOT NULL DEFAULT 0,
                    isPinned        INTEGER NOT NULL DEFAULT 0,
                    pinOrder        INTEGER,
                    title           TEXT,
                    crc32           INTEGER NOT NULL
                );

                CREATE INDEX IF NOT EXISTS idx_clips_createdAt ON clips(createdAt DESC);
                CREATE INDEX IF NOT EXISTS idx_clips_isPinned  ON clips(isPinned, pinOrder);
                CREATE INDEX IF NOT EXISTS idx_clips_crc32     ON clips(crc32);

                CREATE VIRTUAL TABLE IF NOT EXISTS clips_fts USING fts5(
                    content,
                    title,
                    content='clips',
                    content_rowid='id'
                );

                CREATE TRIGGER IF NOT EXISTS clips_ai AFTER INSERT ON clips BEGIN
                    INSERT INTO clips_fts(rowid, content, title) VALUES (new.id, new.content, new.title);
                END;

                CREATE TRIGGER IF NOT EXISTS clips_ad AFTER DELETE ON clips BEGIN
                    INSERT INTO clips_fts(clips_fts, rowid, content, title)
                    VALUES ('delete', old.id, old.content, old.title);
                END;

                CREATE TRIGGER IF NOT EXISTS clips_au AFTER UPDATE ON clips BEGIN
                    INSERT INTO clips_fts(clips_fts, rowid, content, title)
                    VALUES ('delete', old.id, old.content, old.title);
                    INSERT INTO clips_fts(rowid, content, title) VALUES (new.id, new.content, new.title);
                END;
            """)
        }

        try migrator.migrate(pool)
    }

    func insert(_ entry: ClipboardEntry) async throws {
        guard let pool = dbPool else { return }
        try await pool.write { db in
            var e = entry
            try e.insert(db)
        }
        try await enforceHistoryLimit()
    }

    /// Inserts a new clip, or — if an identical clip already exists — bumps that existing
    /// clip to the top of history by refreshing its createdAt. Atomic (find-or-insert happens
    /// in one write transaction, so concurrent captures can't race a check-then-insert).
    func store(_ entry: ClipboardEntry) async throws {
        guard let pool = dbPool else { return }
        try await pool.write { db in
            // Match on crc32 AND contentType so a text/image/rtf/file collision can't merge.
            if let id = try Int64.fetchOne(db, sql: """
                SELECT id FROM clips WHERE crc32 = ? AND contentType = ?
                ORDER BY createdAt DESC LIMIT 1
                """, arguments: [entry.crc32, entry.contentType]) {
                try db.execute(sql: "UPDATE clips SET createdAt = ? WHERE id = ?",
                               arguments: [entry.createdAt, id])
            } else {
                var e = entry
                try e.insert(db)
            }
        }
        try await enforceHistoryLimit()
    }

    func fetchRecent(limit: Int = 200) async throws -> [ClipboardEntry] {
        guard let pool = dbPool else { return [] }
        return try await pool.read { db in
            try ClipboardEntry.fetchAll(db, sql: """
                SELECT * FROM clips
                ORDER BY isPinned DESC,
                         CASE WHEN isPinned = 1 THEN pinOrder ELSE NULL END ASC,
                         createdAt DESC
                LIMIT ?
            """, arguments: [limit])
        }
    }

    func search(_ query: String, limit: Int = 200) async throws -> [ClipboardEntry] {
        guard let pool = dbPool else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return try await fetchRecent(limit: limit) }

        // Partial (substring) matching: every whitespace-separated token must appear somewhere
        // in the clip's content or title. We deliberately use `LIKE '%token%'` rather than FTS5
        // here: FTS5 MATCH only prefix-matches at token boundaries (`"foo"*` matches "foobar" but
        // NOT "barfoo" or the middle of a word), which forced users to type the start of a whole
        // word to get a hit. LIKE gives true substring matching. `lower()` on both sides makes it
        // case-insensitive for non-ASCII too (SQLite's built-in LIKE only folds ASCII case).
        // Results are ordered most-recent-first (pinned clips still lead), matching fetchRecent.
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)

        var clauses: [String] = []
        var arguments: [DatabaseValueConvertible] = []
        for token in tokens {
            let pattern = "%\(Self.escapeLikePattern(token.lowercased()))%"
            clauses.append("(lower(content) LIKE ? ESCAPE '\\' OR lower(IFNULL(title, '')) LIKE ? ESCAPE '\\')")
            arguments.append(pattern)
            arguments.append(pattern)
        }
        arguments.append(limit)

        let whereClause = clauses.joined(separator: " AND ")

        return try await pool.read { db in
            try ClipboardEntry.fetchAll(db, sql: """
                SELECT * FROM clips
                WHERE \(whereClause)
                ORDER BY isPinned DESC,
                         CASE WHEN isPinned = 1 THEN pinOrder ELSE NULL END ASC,
                         createdAt DESC
                LIMIT ?
            """, arguments: StatementArguments(arguments))
        }
    }

    /// Escapes LIKE wildcards (`%`, `_`) and the escape char (`\`) so user input is matched
    /// literally. Paired with `ESCAPE '\'` in the query. Backslash must be escaped first.
    private static func escapeLikePattern(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "%", with: "\\%")
         .replacingOccurrences(of: "_", with: "\\_")
    }

    func isDuplicate(crc32: UInt32) async throws -> Bool {
        guard let pool = dbPool else { return false }
        return try await pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM clips WHERE crc32 = ? ORDER BY createdAt DESC LIMIT 1", arguments: [crc32]) ?? 0 > 0
        }
    }

    /// Flips a clip's pinned state based on its *current* row in the database, not any
    /// caller-supplied snapshot — the read and write happen in the same transaction so the
    /// decision can never be made from stale data. Returns the new isPinned state.
    @discardableResult
    func togglePin(id: Int64) async throws -> Bool {
        guard let pool = dbPool else { return false }
        return try await pool.write { db in
            guard let isPinned = try Bool.fetchOne(db, sql: "SELECT isPinned FROM clips WHERE id = ?", arguments: [id]) else {
                return false
            }
            if isPinned {
                try db.execute(sql: "UPDATE clips SET isPinned = 0, pinOrder = NULL WHERE id = ?", arguments: [id])
                return false
            } else {
                let maxOrder = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(pinOrder), 0) FROM clips WHERE isPinned = 1") ?? 0
                try db.execute(sql: "UPDATE clips SET isPinned = 1, pinOrder = ? WHERE id = ?", arguments: [maxOrder + 1, id])
                return true
            }
        }
    }

    func delete(_ entry: ClipboardEntry) async throws {
        guard let pool = dbPool, let id = entry.id else { return }
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM clips WHERE id = ?", arguments: [id])
        }
    }

    func clearHistory() async throws {
        guard let pool = dbPool else { return }
        try await pool.write { db in
            try db.execute(sql: "DELETE FROM clips WHERE isPinned = 0")
        }
    }

    func recordPaste(id: Int64) async throws {
        guard let pool = dbPool else { return }
        let now = Date()
        try await pool.write { db in
            try db.execute(sql: """
                UPDATE clips SET createdAt = ?, lastPastedAt = ?, pasteCount = pasteCount + 1 WHERE id = ?
            """, arguments: [now, now, id])
        }
    }

    func vacuum() async throws {
        guard let pool = dbPool else { return }
        try await pool.write { db in
            try db.execute(sql: "VACUUM")
        }
    }

    private func enforceHistoryLimit() async throws {
        guard let pool = dbPool else { return }
        let limit = historyLimit
        try await pool.write { db in
            try db.execute(sql: """
                DELETE FROM clips
                WHERE isPinned = 0 AND id NOT IN (
                    SELECT id FROM clips
                    WHERE isPinned = 0
                    ORDER BY createdAt DESC
                    LIMIT ?
                )
            """, arguments: [limit])
        }
    }
}

private extension Int {
    func clamped(to range: ClosedRange<Int>, default defaultValue: Int) -> Int {
        guard self > 0 else { return defaultValue }
        return Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}

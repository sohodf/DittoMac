import Testing
import Foundation
import GRDB
@testable import DittoMac

/// Each test gets its own `DatabaseManager` instance (not `.shared`) backed by a fresh temp-file
/// database, so tests never touch the real Application Support clips.db. Swift Testing creates a
/// new instance of this type per @Test, so `init`/`deinit` act as per-test setup/teardown.
final class DatabaseManagerTests {
    let db: DatabaseManager
    private let tempURL: URL

    init() throws {
        db = DatabaseManager()
        tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("DittoMacTests-\(UUID().uuidString).sqlite")
        try db.setup(at: tempURL)
    }

    deinit {
        let path = tempURL.path
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + "-wal")
        try? FileManager.default.removeItem(atPath: path + "-shm")
    }

    private func makeEntry(text: String) -> ClipboardEntry {
        ClipboardEntry(
            id: nil,
            contentType: .text,
            content: text,
            contentRTF: nil,
            contentImage: nil,
            contentFiles: nil,
            sourceApp: "com.test.app",
            sourceAppName: "Test App",
            createdAt: Date(),
            lastPastedAt: nil,
            pasteCount: 0,
            isPinned: false,
            pinOrder: nil,
            title: nil,
            crc32: 0
        )
    }

    /// Inserts an entry with unique `text` and returns its assigned row id.
    private func insertEntry(text: String) async throws -> Int64 {
        try await db.insert(makeEntry(text: text))
        let inserted = try await db.fetchRecent().first { $0.content == text }
        return try #require(inserted?.id)
    }

    /// Builds an entry with an explicit `crc32`, `contentType` and `createdAt` — the fields the
    /// dedup path in `store(_:)` keys on / bumps.
    private func makeEntry(
        text: String,
        crc32: UInt32,
        contentType: ContentType = .text,
        createdAt: Date
    ) -> ClipboardEntry {
        ClipboardEntry(
            id: nil,
            contentType: contentType,
            content: text,
            contentRTF: nil,
            contentImage: contentType == .image ? Data([0x1]) : nil,
            contentFiles: nil,
            sourceApp: "com.test.app",
            sourceAppName: "Test App",
            createdAt: createdAt,
            lastPastedAt: nil,
            pasteCount: 0,
            isPinned: false,
            pinOrder: nil,
            title: nil,
            crc32: crc32
        )
    }

    // MARK: - insert / fetchRecent baseline

    @Test func insert_and_fetchRecent_roundTrip() async throws {
        _ = try await insertEntry(text: "first")
        _ = try await insertEntry(text: "second")

        let recent = try await db.fetchRecent()
        #expect(recent.count == 2)
        // createdAt DESC: most recently inserted first
        #expect(recent.first?.content == "second")
    }

    // MARK: - store (dedup / bump-to-top)

    @Test func store_newContent_insertsRow() async throws {
        try await db.store(makeEntry(text: "brand new", crc32: 1, createdAt: Date()))

        let recent = try await db.fetchRecent()
        #expect(recent.count == 1)
        #expect(recent.first?.content == "brand new")
    }

    /// The core "misses many clips" bug: re-copying content that already exists used to be
    /// silently dropped. It must instead resurface that entry at the top of history — without
    /// creating a duplicate row.
    @Test func store_duplicateContent_doesNotDuplicate_andBumpsToTop() async throws {
        let base = Date(timeIntervalSince1970: 1_000_000)
        try await db.store(makeEntry(text: "A", crc32: 1, createdAt: base))
        try await db.store(makeEntry(text: "B", crc32: 2, createdAt: base.addingTimeInterval(1)))
        // Re-copy A later — same crc32, newer timestamp.
        try await db.store(makeEntry(text: "A", crc32: 1, createdAt: base.addingTimeInterval(2)))

        let recent = try await db.fetchRecent()
        #expect(recent.count == 2)          // no duplicate row for A
        #expect(recent.first?.crc32 == 1)   // A bumped back to the top
        #expect(recent.first?.content == "A")
    }

    /// Dedup is keyed on crc32 AND contentType, so a hash collision across content types must
    /// not merge unrelated clips.
    @Test func store_sameCrc_differentContentType_areKeptSeparate() async throws {
        let base = Date(timeIntervalSince1970: 1_000_000)
        try await db.store(makeEntry(text: "text", crc32: 7, contentType: .text, createdAt: base))
        try await db.store(makeEntry(text: "[img]", crc32: 7, contentType: .image, createdAt: base.addingTimeInterval(1)))

        let recent = try await db.fetchRecent()
        #expect(recent.count == 2)
    }

    /// Bumping a duplicate's createdAt must not disturb pinned-first ordering: a pinned entry
    /// stays at the top (it sorts by pinOrder, not createdAt) when re-copied.
    @Test func store_duplicate_preservesPinnedOrdering() async throws {
        let base = Date(timeIntervalSince1970: 1_000_000)
        try await db.store(makeEntry(text: "pinned", crc32: 1, createdAt: base))
        let pinnedID = try #require(try await db.fetchRecent().first { $0.crc32 == 1 }?.id)
        try await db.togglePin(id: pinnedID)

        try await db.store(makeEntry(text: "recent", crc32: 2, createdAt: base.addingTimeInterval(1)))
        // Re-copy the pinned entry.
        try await db.store(makeEntry(text: "pinned", crc32: 1, createdAt: base.addingTimeInterval(2)))

        let recent = try await db.fetchRecent()
        #expect(recent.count == 2)
        let first = try #require(recent.first)
        #expect(first.id == pinnedID)
        #expect(first.isPinned == true)
    }

    // MARK: - search (partial / substring matching)

    /// The core search bug: a query in the *middle* of a word must match. FTS5 prefix queries
    /// only matched token starts, so "Manager" would not find "DatabaseManager" — users had to
    /// type the whole word. Substring matching must find it.
    @Test func search_matchesSubstringInMiddleOfWord() async throws {
        _ = try await insertEntry(text: "DatabaseManager")

        let results = try await db.search("Manager")
        #expect(results.count == 1)
        #expect(results.first?.content == "DatabaseManager")
    }

    /// Prefix matches must keep working too.
    @Test func search_matchesPrefix() async throws {
        _ = try await insertEntry(text: "hello world")

        let results = try await db.search("hel")
        #expect(results.count == 1)
    }

    /// Search is case-insensitive.
    @Test func search_isCaseInsensitive() async throws {
        _ = try await insertEntry(text: "The Quick Brown Fox")

        let results = try await db.search("brown")
        #expect(results.count == 1)
    }

    /// Multiple tokens are ANDed and may appear in any order / anywhere in the content.
    @Test func search_multipleTokens_allMustMatch_inAnyOrder() async throws {
        _ = try await insertEntry(text: "the quick brown fox")
        _ = try await insertEntry(text: "the lazy dog")

        let both = try await db.search("fox quick")
        #expect(both.count == 1)
        #expect(both.first?.content == "the quick brown fox")

        let none = try await db.search("fox dog")
        #expect(none.isEmpty)
    }

    /// Results come back most-recent-first (pinned lead), matching fetchRecent's ordering.
    @Test func search_ordersMostRecentFirst() async throws {
        let older = makeEntry(text: "match one", crc32: 1, createdAt: Date(timeIntervalSince1970: 1_000_000))
        let newer = makeEntry(text: "match two", crc32: 2, createdAt: Date(timeIntervalSince1970: 1_000_100))
        try await db.store(older)
        try await db.store(newer)

        let results = try await db.search("match")
        #expect(results.count == 2)
        #expect(results.first?.content == "match two")
    }

    /// LIKE wildcards in the query are treated literally, not as wildcards.
    @Test func search_treatsWildcardsLiterally() async throws {
        _ = try await insertEntry(text: "100% done")
        _ = try await insertEntry(text: "50 cents")

        let results = try await db.search("100%")
        #expect(results.count == 1)
        #expect(results.first?.content == "100% done")
    }

    // MARK: - togglePin

    @Test func togglePin_onUnpinnedEntry_setsIsPinnedAndPinOrder() async throws {
        let id = try await insertEntry(text: "pin me")

        let nowPinned = try await db.togglePin(id: id)

        #expect(nowPinned == true)
        let entry = try #require(try await db.fetchRecent().first { $0.id == id })
        #expect(entry.isPinned == true)
        #expect(entry.pinOrder == 1)
    }

    @Test func togglePin_onPinnedEntry_clearsIsPinnedAndPinOrder() async throws {
        let id = try await insertEntry(text: "pin then unpin")
        try await db.togglePin(id: id)

        let nowPinned = try await db.togglePin(id: id)

        #expect(nowPinned == false)
        let entry = try #require(try await db.fetchRecent().first { $0.id == id })
        #expect(entry.isPinned == false)
        #expect(entry.pinOrder == nil)
    }

    /// Regression guard for the bug fixed here: the old implementation decided pin-vs-unpin
    /// from a caller-supplied `ClipboardEntry.isPinned` snapshot, which could be stale (e.g. a
    /// SwiftUI row that hadn't re-rendered yet), causing a toggle to go the wrong direction.
    /// `togglePin(id:)` takes only an id, so there's no stale struct to pass in — this proves
    /// each call is driven purely by the database's current state.
    @Test func togglePin_twiceInARow_returnsToOriginalState() async throws {
        let id = try await insertEntry(text: "round trip")

        try await db.togglePin(id: id)
        try await db.togglePin(id: id)

        let entry = try #require(try await db.fetchRecent().first { $0.id == id })
        #expect(entry.isPinned == false)
        #expect(entry.pinOrder == nil)
    }

    @Test func togglePin_missingId_doesNotThrowAndIsNoOp() async throws {
        let nowPinned = try await db.togglePin(id: 999_999)
        #expect(nowPinned == false)
    }

    @Test func multiplePins_getIncreasingPinOrder_andFetchOrderIsPinnedFirst() async throws {
        let idA = try await insertEntry(text: "a")
        let idB = try await insertEntry(text: "b")
        let idC = try await insertEntry(text: "unpinned")

        try await db.togglePin(id: idA)
        try await db.togglePin(id: idB)

        let all = try await db.fetchRecent()
        let a = try #require(all.first { $0.id == idA })
        let b = try #require(all.first { $0.id == idB })
        let c = try #require(all.first { $0.id == idC })

        #expect(a.pinOrder == 1)
        #expect(b.pinOrder == 2)
        #expect(c.isPinned == false)

        // Pinned entries sort before unpinned, ordered by pinOrder ascending among themselves.
        let pinnedIDs = all.filter(\.isPinned).map(\.id)
        #expect(pinnedIDs == [idA, idB])
        #expect(all.first?.id == idA)
    }

    @Test func togglePin_concurrentCalls_areSerializedAndConsistent() async throws {
        let id = try await insertEntry(text: "concurrent")

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<6 {
                group.addTask { try await self.db.togglePin(id: id) }
            }
            try await group.waitForAll()
        }

        // 6 toggles from an unpinned start returns to unpinned.
        let entry = try #require(try await db.fetchRecent().first { $0.id == id })
        #expect(entry.isPinned == false)
        #expect(entry.pinOrder == nil)
    }
}

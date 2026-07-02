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

    // MARK: - insert / fetchRecent baseline

    @Test func insert_and_fetchRecent_roundTrip() async throws {
        _ = try await insertEntry(text: "first")
        _ = try await insertEntry(text: "second")

        let recent = try await db.fetchRecent()
        #expect(recent.count == 2)
        // createdAt DESC: most recently inserted first
        #expect(recent.first?.content == "second")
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

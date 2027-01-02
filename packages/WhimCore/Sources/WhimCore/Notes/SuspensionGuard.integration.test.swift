import Foundation
import XCTest
import GRDB
@testable import WhimCore

final class SuspensionGuardIntegrationTests: XCTestCase {
    // Break: watchOS suspends the process while SQLite holds a lock on the shared database file.
    func testStoreAndJournalAskForTimeBeforeTheyLockTheDatabaseAndGiveItBackAfterwards() async throws {
        let url = try temporaryDatabase()
        let system = ActivityProbe()
        let suspension = SuspensionGuard(activity: system.perform)
        let store = try SQLiteWhimStore.open(at: url, suspension: suspension)
        let journal = try ConnectivityJournal(databaseURL: url, suspension: suspension)
        await system.waitUntilIdle()
        let opened = system.requests
        XCTAssertGreaterThan(opened, 0, "Opening and migrating lock the file too")

        try journal.append(.init(payload: .deletion(NoteID())))
        await system.waitUntilIdle()
        XCTAssertEqual(system.requests, opened + 1)

        _ = try await store.note(id: NoteID())
        await system.waitUntilIdle()
        XCTAssertEqual(system.requests, opened + 2, "Reads lock the file as well")
    }

    func testActivityCoversTheWholeTransactionIncludingAFailedOne() async throws {
        let system = ActivityProbe()
        let database = GuardedDatabase(try DatabaseQueue(path: temporaryDatabase().path),
            suspension: SuspensionGuard(activity: system.perform))
        try database.writeNow { db in
            try db.execute(sql: "CREATE TABLE item (id INTEGER PRIMARY KEY)")
            XCTAssertTrue(system.isActive)
        }
        await system.waitUntilIdle()
        XCTAssertThrowsError(try database.writeNow { db in try db.execute(sql: "INSERT INTO missing VALUES (1)") })
        await system.waitUntilIdle()
        XCTAssertEqual(system.requests, 2)
    }

    func testOverlappingWorkSharesOneActivity() async throws {
        let system = ActivityProbe()
        let suspension = SuspensionGuard(activity: system.perform)
        let database = GuardedDatabase(try DatabaseQueue(path: temporaryDatabase().path), suspension: suspension)
        suspension.begin()
        for _ in 0..<20 { try database.writeNow { try $0.execute(sql: "CREATE TABLE IF NOT EXISTS item (id INTEGER)") } }
        XCTAssertTrue(system.isActive)
        XCTAssertEqual(system.requests, 1)
        suspension.end()
        await system.waitUntilIdle()
        XCTAssertEqual(system.requests, 1)
    }

    // Break: expiry makes the work fail, or leaves later work relying on an activity that is gone.
    func testExpiryReleasesTheSystemWithoutFailingWorkAndLaterWorkAsksAgain() async throws {
        let system = ActivityProbe()
        let suspension = SuspensionGuard(activity: system.perform)
        let database = GuardedDatabase(try DatabaseQueue(path: temporaryDatabase().path), suspension: suspension)
        suspension.begin()
        XCTAssertTrue(system.isActive)
        system.expire()
        await system.waitUntilIdle()
        try database.writeNow { try $0.execute(sql: "CREATE TABLE item (id INTEGER)") }
        XCTAssertEqual(system.requests, 2)
        suspension.end()
        await system.waitUntilIdle()
    }

    private func temporaryDatabase() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appendingPathComponent("whim.sqlite")
    }
}

private extension GuardedDatabase {
    /// An async test would otherwise select the async overload.
    func writeNow(_ updates: (Database) throws -> Void) throws { try write(updates) }
}

/// `ProcessInfo.performExpiringActivity`: an activity lasts until its block returns.
private final class ActivityProbe: @unchecked Sendable {
    private let condition = NSCondition()
    private var active = 0
    private var requested = 0
    private var latest: (@Sendable (Bool) -> Void)?

    var requests: Int { condition.withLock { requested } }

    @Sendable func perform(_ work: @escaping @Sendable (Bool) -> Void) {
        condition.withLock { requested += 1; active += 1; latest = work }
        Thread.detachNewThread { [self] in
            work(false)
            condition.withLock { active -= 1; condition.broadcast() }
        }
    }
    func expire() { condition.withLock { latest }?(true) }
    var isActive: Bool { condition.withLock { active > 0 } }
    func waitUntilIdle() async {
        for _ in 0..<500 where condition.withLock({ active > 0 }) { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(condition.withLock { active }, 0, "The system activity was never given back")
    }
}

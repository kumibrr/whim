import Foundation
import GRDB

/// watchOS terminates a process that is suspended while it holds a lock on a database in
/// the shared container (0xDEAD10CC). Ask for time while database work is in progress.
///
/// Overlapping work shares one system activity. Expiry never fails the work: saving a
/// Recording or a peer message matters more than giving the time back early.
final class SuspensionGuard: @unchecked Sendable {
    typealias Activity = @Sendable (@escaping @Sendable (_ expired: Bool) -> Void) -> Void

    static let shared: SuspensionGuard = {
        #if os(watchOS)
        SuspensionGuard { work in
            ProcessInfo.processInfo.performExpiringActivity(withReason: "app.whim.database") { work($0) }
        }
        #else
        SuspensionGuard(activity: nil)
        #endif
    }()

    private final class Hold: Sendable {
        private let finished = DispatchSemaphore(value: 0)
        func wait() { finished.wait() }
        func finish() { finished.signal() }
    }

    private let activity: Activity?
    private let lock = NSLock()
    private var depth = 0
    private var hold: Hold?

    init(activity: Activity?) { self.activity = activity }

    /// Balance every call with `end()`.
    func begin() {
        guard let activity else { return }
        let started = lock.withLock { () -> Hold? in
            depth += 1
            guard hold == nil else { return nil }
            let value = Hold()
            hold = value
            return value
        }
        guard let started else { return }
        // The system keeps the process running until this block returns, and calls it
        // again with `expired` while the first call is still waiting.
        activity { [weak self] expired in
            if expired {
                self?.expire(started)
                started.finish()
            } else {
                started.wait()
            }
        }
    }

    func end() {
        guard activity != nil else { return }
        lock.withLock { () -> Hold? in
            depth = max(0, depth - 1)
            guard depth == 0 else { return nil }
            defer { hold = nil }
            return hold
        }?.finish()
    }

    /// Later work asks the system again instead of relying on an activity that is gone.
    private func expire(_ expired: Hold) {
        lock.withLock { if hold === expired { hold = nil } }
    }
}

/// A database queue whose every access is covered by a `SuspensionGuard`. Reads count too:
/// they also lock the file.
struct GuardedDatabase: Sendable {
    private let queue: DatabaseQueue
    private let suspension: SuspensionGuard

    init(_ queue: DatabaseQueue, suspension: SuspensionGuard) {
        self.queue = queue
        self.suspension = suspension
    }

    func read<T>(_ value: (Database) throws -> T) throws -> T {
        suspension.begin(); defer { suspension.end() }
        return try queue.read(value)
    }
    func read<T: Sendable>(_ value: @Sendable (Database) throws -> T) async throws -> T {
        suspension.begin(); defer { suspension.end() }
        return try await queue.read(value)
    }
    func write<T>(_ updates: (Database) throws -> T) throws -> T {
        suspension.begin(); defer { suspension.end() }
        return try queue.write(updates)
    }
    func write<T: Sendable>(_ updates: @Sendable (Database) throws -> T) async throws -> T {
        suspension.begin(); defer { suspension.end() }
        return try await queue.write(updates)
    }
}

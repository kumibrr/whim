import Foundation

/// Asks iOS not to suspend the app until `release`, so that a Note recorded on the Lock Screen
/// can be sent before the app sleeps. iOS grants a limited time, after which delivery resumes
/// at the next opportunity as before.
final class BackgroundHold: Sendable {
    private let released = DispatchSemaphore(value: 0)

    init(reason: String) {
        #if os(iOS)
        let released = released
        ProcessInfo.processInfo.performExpiringActivity(withReason: reason) { expired in
            // The activity lasts until this block returns. iOS calls it again when time is up.
            if expired { released.signal() } else { released.wait() }
        }
        #endif
    }

    func release() { released.signal() }
}

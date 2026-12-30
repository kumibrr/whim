import AVFoundation
import Foundation
#if os(watchOS)
import WatchKit
#endif

/// Watch microphone session policy. Pairs `AVAudioSession` with a `WKExtendedRuntimeSession`
/// so ongoing capture survives wrist-down/screen-dim and keeps Whim frontmost on wake.
public struct WatchAudioSessionAdapter: Sendable {
    private let configure: @Sendable () throws -> Void
    private let setActive: @Sendable (Bool) throws -> Void
    private let startExtendedRuntime: @Sendable () -> Void
    private let stopExtendedRuntime: @Sendable () -> Void

    public init() {
        configure = Self.configureSession
        setActive = { active in
            #if os(watchOS)
            try AVAudioSession.sharedInstance().setActive(active,
                options: active ? [] : .notifyOthersOnDeactivation)
            #endif
        }
        startExtendedRuntime = {
            #if os(watchOS)
            SystemWatchExtendedRuntimeController.shared.start()
            #endif
        }
        stopExtendedRuntime = {
            #if os(watchOS)
            SystemWatchExtendedRuntimeController.shared.stop()
            #endif
        }
    }

    init(
        configure: @escaping @Sendable () throws -> Void,
        setActive: @escaping @Sendable (Bool) throws -> Void,
        startExtendedRuntime: @escaping @Sendable () -> Void = {},
        stopExtendedRuntime: @escaping @Sendable () -> Void = {}
    ) {
        self.configure = configure
        self.setActive = setActive
        self.startExtendedRuntime = startExtendedRuntime
        self.stopExtendedRuntime = stopExtendedRuntime
    }

    /// watchOS offers Bluetooth microphones as inputs only when the session allows HFP devices.
    static func configureSession() throws {
        #if os(watchOS)
        try AVAudioSession.sharedInstance().setCategory(.record, mode: .default, options: [.allowBluetoothHFP])
        #endif
    }

    public func activate() throws {
        try configure()
        try setActive(true)
        startExtendedRuntime()
    }

    public func deactivate() {
        stopExtendedRuntime()
        try? setActive(false)
    }
}

#if os(watchOS)
private final class SystemWatchExtendedRuntimeController: NSObject, WKExtendedRuntimeSessionDelegate,
    @unchecked Sendable {
    static let shared = SystemWatchExtendedRuntimeController()
    private let lock = NSLock()
    private var session: WKExtendedRuntimeSession?

    func start() {
        let previous = lock.withLock { () -> WKExtendedRuntimeSession? in
            let old = session
            let next = WKExtendedRuntimeSession()
            next.delegate = self
            session = next
            next.start()
            return old
        }
        if let previous, previous.state != .invalid {
            previous.invalidate()
        }
    }

    func stop() {
        let active = lock.withLock { () -> WKExtendedRuntimeSession? in
            let current = session
            session = nil
            return current
        }
        if let active, active.state != .invalid {
            active.invalidate()
        }
    }

    func extendedRuntimeSessionDidStart(_ extendedRuntimeSession: WKExtendedRuntimeSession) {}

    func extendedRuntimeSessionWillExpire(_ extendedRuntimeSession: WKExtendedRuntimeSession) {
        lock.withLock {
            if session === extendedRuntimeSession { session = nil }
        }
    }

    func extendedRuntimeSession(
        _ extendedRuntimeSession: WKExtendedRuntimeSession,
        didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason,
        error: Error?
    ) {
        lock.withLock {
            if session === extendedRuntimeSession { session = nil }
        }
    }
}
#endif

import Foundation
import Sentry

public protocol GlitchTipSDKAdapting: Sendable {
    func start(configuration: GlitchTipConfiguration, isEnabled: @escaping @Sendable () -> Bool)
    func close()
    func capture(error: any Error, context: [String: String])
}

public struct SentryGlitchTipAdapter: GlitchTipSDKAdapting {
    public init() {}

    public func start(configuration: GlitchTipConfiguration, isEnabled: @escaping @Sendable () -> Bool) {
        SentrySDK.start { options in
            options.dsn = configuration.dsn
            options.environment = configuration.environment
            if let releaseName = configuration.releaseName {
                options.releaseName = releaseName
            }
            options.sendDefaultPii = false
            options.enableTracing = false
            options.tracesSampleRate = 0
            #if os(iOS)
            options.attachScreenshot = false
            options.attachViewHierarchy = false
            #endif
            options.beforeSend = { event in
                guard isEnabled() else { return nil }
                return event
            }
        }
    }

    public func close() {
        SentrySDK.close()
    }

    public func capture(error: any Error, context: [String: String]) {
        SentrySDK.capture(error: error) { scope in
            for (key, value) in context {
                scope.setExtra(value: value, key: key)
            }
        }
    }
}

public final class GlitchTipReporter: @unchecked Sendable {
    public static let shared = GlitchTipReporter()

    private let preferences: any GlitchTipPreferencesStoring
    private let adapter: any GlitchTipSDKAdapting
    private let lock = NSLock()
    private var configuration: GlitchTipConfiguration?
    private var started = false

    public init(
        preferences: any GlitchTipPreferencesStoring = UserDefaultsGlitchTipPreferencesStore(),
        adapter: any GlitchTipSDKAdapting = SentryGlitchTipAdapter()
    ) {
        self.preferences = preferences
        self.adapter = adapter
    }

    public func configure(
        infoDictionary: [String: Any] = Bundle.main.infoDictionary ?? [:],
        isDebug: Bool = GlitchTipConfiguration.defaultIsDebug
    ) {
        let parsed = GlitchTipConfiguration.from(infoDictionary: infoDictionary, isDebug: isDebug)
        let shouldStart: GlitchTipConfiguration? = lock.withLock {
            configuration = parsed
            guard let parsed, preferences.isEnabled(), !started else { return nil }
            started = true
            return parsed
        }
        if let shouldStart {
            let prefs = preferences
            adapter.start(configuration: shouldStart) { prefs.isEnabled() }
        }
    }

    public func isEnabled() -> Bool {
        preferences.isEnabled()
    }

    public func setEnabled(_ enabled: Bool) {
        preferences.setEnabled(enabled)
        reconcileState()
    }

    public func reset() {
        preferences.reset()
        reconcileState()
    }

    public func capture(_ error: any Error, context: [String: String] = [:]) {
        let canCapture = lock.withLock { started && preferences.isEnabled() }
        guard canCapture else { return }
        adapter.capture(error: error, context: context)
    }

    private func reconcileState() {
        enum Action {
            case start(GlitchTipConfiguration)
            case close
            case none
        }
        let action: Action = lock.withLock {
            let enabled = preferences.isEnabled()
            if enabled, let configuration, !started {
                started = true
                return .start(configuration)
            } else if !enabled, started {
                started = false
                return .close
            }
            return .none
        }
        switch action {
        case let .start(configuration):
            let prefs = preferences
            adapter.start(configuration: configuration) { prefs.isEnabled() }
        case .close:
            adapter.close()
        case .none:
            break
        }
    }
}

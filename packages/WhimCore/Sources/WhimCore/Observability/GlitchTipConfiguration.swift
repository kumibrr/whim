import Foundation

public struct GlitchTipConfiguration: Equatable, Sendable {
    public static let infoPlistKey = "WhimGlitchTipDSN"

    #if DEBUG
    public static let defaultIsDebug = true
    #else
    public static let defaultIsDebug = false
    #endif

    public let dsn: String
    public let environment: String
    public let releaseName: String?

    public init(dsn: String, environment: String, releaseName: String? = nil) {
        self.dsn = dsn
        self.environment = environment
        self.releaseName = releaseName
    }

    public static func from(
        infoDictionary: [String: Any],
        isDebug: Bool = defaultIsDebug
    ) -> GlitchTipConfiguration? {
        guard let raw = infoDictionary[infoPlistKey] as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("$("),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }

        let environment = isDebug ? "debug" : "production"
        let bundleID = (infoDictionary["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let shortVersion = (infoDictionary["CFBundleShortVersionString"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let buildVersion = (infoDictionary["CFBundleVersion"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        let releaseName: String?
        if let bundleID, !bundleID.isEmpty, let shortVersion, !shortVersion.isEmpty {
            if let buildVersion, !buildVersion.isEmpty {
                releaseName = "\(bundleID)@\(shortVersion)+\(buildVersion)"
            } else {
                releaseName = "\(bundleID)@\(shortVersion)"
            }
        } else {
            releaseName = nil
        }

        return GlitchTipConfiguration(dsn: trimmed, environment: environment, releaseName: releaseName)
    }
}

public protocol GlitchTipPreferencesStoring: Sendable {
    func isEnabled() -> Bool
    func setEnabled(_ enabled: Bool)
    func reset()
}

public final class UserDefaultsGlitchTipPreferencesStore: GlitchTipPreferencesStoring, @unchecked Sendable {
    private static let key = "observability.v1.glitchTipEnabled"
    private let defaults: UserDefaults
    private let defaultEnabled: Bool
    private let lock = NSLock()

    public init(
        suiteName: String = WhimProductionComposition.preferenceSuiteName,
        defaultEnabled: Bool = !GlitchTipConfiguration.defaultIsDebug
    ) {
        self.defaults = UserDefaults(suiteName: suiteName) ?? .standard
        self.defaultEnabled = defaultEnabled
    }

    public func isEnabled() -> Bool {
        lock.withLock {
            if let stored = defaults.object(forKey: Self.key) as? Bool {
                return stored
            }
            return defaultEnabled
        }
    }

    public func setEnabled(_ enabled: Bool) {
        lock.withLock {
            defaults.set(enabled, forKey: Self.key)
        }
    }

    public func reset() {
        lock.withLock {
            defaults.removeObject(forKey: Self.key)
        }
    }
}

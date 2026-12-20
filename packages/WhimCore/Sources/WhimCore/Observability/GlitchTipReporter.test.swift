import Foundation
import XCTest
@testable import WhimCore

final class GlitchTipReporterTests: XCTestCase {
    private final class MemoryPreferencesStore: GlitchTipPreferencesStoring, @unchecked Sendable {
        private let defaultEnabled: Bool
        private var stored: Bool?
        private let lock = NSLock()
        init(defaultEnabled: Bool) { self.defaultEnabled = defaultEnabled }
        func isEnabled() -> Bool { lock.withLock { stored ?? defaultEnabled } }
        func setEnabled(_ enabled: Bool) { lock.withLock { stored = enabled } }
        func reset() { lock.withLock { stored = nil } }
    }

    private final class SpyAdapter: GlitchTipSDKAdapting, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var startedConfigurations: [GlitchTipConfiguration] = []
        private(set) var closeCount = 0
        private(set) var capturedErrors: [(String, [String: String])] = []
        private var lastEnabledCheck: (@Sendable () -> Bool)?

        func start(configuration: GlitchTipConfiguration, isEnabled: @escaping @Sendable () -> Bool) {
            lock.withLock {
                startedConfigurations.append(configuration)
                lastEnabledCheck = isEnabled
            }
        }
        func close() { lock.withLock { closeCount += 1 } }
        func capture(error: any Error, context: [String: String]) {
            lock.withLock { capturedErrors.append((error.localizedDescription, context)) }
        }
        func evaluateEnabledCheck() -> Bool? { lock.withLock { lastEnabledCheck?() } }
    }

    private struct SampleError: LocalizedError {
        var errorDescription: String? { "sample failure" }
    }

    func testConfigurationParsesValidDSNAndReleaseMetadata() {
        let info: [String: Any] = [
            GlitchTipConfiguration.infoPlistKey: "https://abc123@glitchtip.example.com/1",
            "CFBundleIdentifier": "app.whim.ios",
            "CFBundleShortVersionString": "1.2.3",
            "CFBundleVersion": "42",
        ]
        let config = GlitchTipConfiguration.from(infoDictionary: info, isDebug: false)
        XCTAssertEqual(config, GlitchTipConfiguration(
            dsn: "https://abc123@glitchtip.example.com/1",
            environment: "production",
            releaseName: "app.whim.ios@1.2.3+42"
        ))
    }

    func testConfigurationRejectsEmptyAndUnresolvedBuildSettings() {
        XCTAssertNil(GlitchTipConfiguration.from(infoDictionary: [:], isDebug: false))
        XCTAssertNil(GlitchTipConfiguration.from(infoDictionary: [GlitchTipConfiguration.infoPlistKey: ""], isDebug: false))
        XCTAssertNil(GlitchTipConfiguration.from(infoDictionary: [GlitchTipConfiguration.infoPlistKey: "$(WHIM_GLITCHTIP_DSN)"], isDebug: false))
        XCTAssertNil(GlitchTipConfiguration.from(infoDictionary: [GlitchTipConfiguration.infoPlistKey: "not-a-url"], isDebug: false))
    }

    func testReporterStartsWhenEnabledAndStopsWhenUserOptsOut() {
        let prefs = MemoryPreferencesStore(defaultEnabled: true)
        let spy = SpyAdapter()
        let reporter = GlitchTipReporter(preferences: prefs, adapter: spy)
        let info: [String: Any] = [GlitchTipConfiguration.infoPlistKey: "https://abc@glitchtip.example.com/1"]

        reporter.configure(infoDictionary: info, isDebug: false)
        XCTAssertEqual(spy.startedConfigurations.count, 1)
        XCTAssertEqual(spy.evaluateEnabledCheck(), true)

        reporter.capture(SampleError(), context: ["operation": "launch"])
        XCTAssertEqual(spy.capturedErrors.count, 1)

        reporter.setEnabled(false)
        XCTAssertEqual(spy.closeCount, 1)
        XCTAssertEqual(spy.evaluateEnabledCheck(), false)

        reporter.capture(SampleError(), context: ["operation": "ignored"])
        XCTAssertEqual(spy.capturedErrors.count, 1)

        reporter.setEnabled(true)
        XCTAssertEqual(spy.startedConfigurations.count, 2)
    }

    func testReporterDoesNotStartWhenDisabledByDefaultInDebug() {
        let prefs = MemoryPreferencesStore(defaultEnabled: false)
        let spy = SpyAdapter()
        let reporter = GlitchTipReporter(preferences: prefs, adapter: spy)
        let info: [String: Any] = [GlitchTipConfiguration.infoPlistKey: "https://abc@glitchtip.example.com/1"]

        reporter.configure(infoDictionary: info, isDebug: true)
        XCTAssertTrue(spy.startedConfigurations.isEmpty)

        reporter.setEnabled(true)
        XCTAssertEqual(spy.startedConfigurations.count, 1)
        XCTAssertEqual(spy.startedConfigurations.first?.environment, "debug")

        reporter.reset()
        XCTAssertFalse(reporter.isEnabled())
        XCTAssertEqual(spy.closeCount, 1)
    }
}

import AppIntents
import Foundation
import WhimCore

struct StopWhimRecordingIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Stop Whim Recording"
    static let description = IntentDescription("Finish the active Recording Session.")
    static var openAppWhenRun: Bool { false }
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }
    @Dependency(default: WhimRuntime.shared) private var runtime: WhimRuntime
    init() {}
    init(runtime: WhimRuntime) { self.runtime = runtime }
    private var captureSource: CaptureSource {
        #if os(watchOS)
        .appleWatch
        #else
        .iphone
        #endif
    }
    @MainActor func perform() async throws -> some IntentResult {
        GlitchTipReporter.shared.configure()
        let client = try await runtime.service()
        _ = try await CaptureEntryService(client: client, source: captureSource).stop()
        return .result()
    }
}

#if os(iOS)
extension StopWhimRecordingIntent: LiveActivityIntent {}

struct StopWhimRecordingActivityIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Whim Recording"
    static var isDiscoverable: Bool { false }
    static var openAppWhenRun: Bool { false }
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }
    @Parameter(title: "Recording Session") var sessionID: String
    @Dependency(default: WhimRuntime.shared) private var runtime: WhimRuntime

    init() {}
    init(sessionID: String, runtime: WhimRuntime = .shared) {
        self.sessionID = sessionID
        self.runtime = runtime
    }

    @MainActor func perform() async throws -> some IntentResult {
        GlitchTipReporter.shared.configure()
        guard let id = UUID(uuidString: sessionID) else { return .result() }
        let client = try await runtime.service()
        _ = try await client.stopRecording(sessionID: RecordingSessionID(rawValue: id))
        return .result()
    }
}
#endif

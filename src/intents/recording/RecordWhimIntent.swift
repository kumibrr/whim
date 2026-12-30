import AppIntents
import WhimCore

struct RecordWhimIntent: AppIntent {
    static let title: LocalizedStringResource = "Record a Whim"
    static var description: IntentDescription {
        #if os(iOS)
        IntentDescription("Start a Recording Session, or stop and send the active recording in Whim.")
        #else
        IntentDescription("Start a Recording Session in Whim.")
        #endif
    }
    static var openAppWhenRun: Bool {
        #if os(watchOS)
        true
        #else
        false
        #endif
    }
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }

    #if os(watchOS)
    @available(watchOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @MainActor func perform() async throws -> some IntentResult {
        WatchRecordRequest.shared.submit()
        return .result()
    }
    #else
    // Prefer background capture. Dynamic continuation still lets permission or
    // activity failures offer to open Whim for recovery.
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }
    @Dependency(default: WhimRuntime.shared) private var runtime: WhimRuntime
    init() {}
    init(runtime: WhimRuntime) { self.runtime = runtime }
    func perform() async throws -> some IntentResult {
        #if WHIM_WIDGET_EXTENSION
        try requireRecordingHostProcess()
        return .result()
        #else
        let result: CaptureEntryResult
        do {
            let client = try await runtime.service()
            let entry = CaptureEntryService(client: client, source: .iphone)
            if try await client.activeRecording() != nil {
                _ = try await entry.stop()
                return .result()
            }
            result = try await entry.record()
        } catch {
            throw needsToContinueInForegroundError("Whim could not update the recording. Open Whim to check microphone access and Live Activity settings.")
        }
        if case .openAppForMicrophonePermission = result {
            throw needsToContinueInForegroundError("Open Whim to allow microphone access and start recording.")
        }
        return .result()
        #endif
    }
    #endif
}

#if os(iOS)
/// Routes the recording shortcut to the app's microphone owner.
extension RecordWhimIntent: AudioRecordingIntent, LiveActivityIntent {}

struct OpenIPhoneRecorderIntent: OpenIntent {
    static let title: LocalizedStringResource = "Record a Whim"
    static var isDiscoverable: Bool { false }
    static var openAppWhenRun: Bool { true }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    // watchOS omits paired-iPhone controls that require the iPhone app to open.
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @available(iOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Screen", default: .recorder)
    var target: Screen

    enum Screen: String, AppEnum {
        case recorder

        static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Whim screen")
        static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.recorder: "Recorder"]
    }

    #if !WHIM_WIDGET_EXTENSION
    private let record: RecordWhimIntent
    // iOS sets dependencies only for the intent it performs itself, not for one inside it.
    init() { self.init(runtime: .shared) }
    init(runtime: WhimRuntime) { record = RecordWhimIntent(runtime: runtime) }

    func perform() async throws -> some IntentResult {
        try await record.perform()
    }
    #endif
}
#endif

#if os(iOS) && !WHIM_WIDGET_EXTENSION
extension RecordWhimIntent: ForegroundContinuableIntent {}
#elseif WHIM_WIDGET_EXTENSION
private func requireRecordingHostProcess() throws {
    throw WhimServiceError.setupRequired("Open Whim to start recording.")
}
#endif

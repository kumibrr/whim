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
    private let notice: any RecordingNoticeShowing
    // iOS sets dependencies only for an intent it performs itself, so set this one here.
    init() { self.init(runtime: .shared) }
    init(runtime: WhimRuntime, notice: any RecordingNoticeShowing = RecordingNoticeAdapter()) {
        self.notice = notice
        self.runtime = runtime
    }
    func perform() async throws -> some IntentResult {
        #if WHIM_WIDGET_EXTENSION
        try requireRecordingHostProcess()
        return .result()
        #else
        do {
            try await toggle()
        } catch {
            let needsMicrophone = error as? WhimServiceError == .permissionDenied
            // First, because the iPhone may be locked and nobody may unlock it.
            await notice.show(needsMicrophone ? .needsMicrophone : .notStarted)
            let message: IntentDialog = needsMicrophone
                ? "Open Whim to allow microphone access and start recording."
                : "Whim could not update the recording. Open Whim to check microphone access and Live Activity settings."
            guard #available(iOS 26, *) else { throw needsToContinueInForegroundError(message) }
            // A control shows no error, so go to Whim without asking.
            do { try await continueInForeground(message, alwaysConfirm: false) }
            catch { throw needsToContinueInForegroundError(message) }
        }
        return .result()
        #endif
    }

    #if !WHIM_WIDGET_EXTENSION
    private func toggle() async throws {
        let client = try await runtime.service()
        let entry = CaptureEntryService(client: client, source: .iphone)
        if try await client.activeRecording() != nil {
            _ = try await entry.stop()
            return
        }
        if case .openAppForMicrophonePermission = try await entry.record() { throw WhimServiceError.permissionDenied }
        await notice.clear()
    }
    #endif
    #endif
}

#if os(iOS)
/// Routes the recording shortcut to the app's microphone owner.
extension RecordWhimIntent: AudioRecordingIntent, LiveActivityIntent {}

/// The control's action before it recorded in the background. A control that iOS drew before
/// an update can still perform it.
struct OpenIPhoneRecorderIntent: OpenIntent {
    static let title: LocalizedStringResource = "Record a Whim"
    static var isDiscoverable: Bool { false }
    static var openAppWhenRun: Bool { true }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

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

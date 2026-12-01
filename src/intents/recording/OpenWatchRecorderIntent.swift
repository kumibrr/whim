#if os(watchOS)
import AppIntents

@available(watchOS 26.0, *)
struct OpenWatchRecorderIntent: OpenIntent {
    static let title: LocalizedStringResource = "Record a Whim"
    static var isDiscoverable: Bool { false }
    static var supportedModes: IntentModes { .foreground(.immediate) }

    @available(watchOS 27.0, *)
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Screen", default: .recorder)
    var target: Screen

    enum Screen: String, AppEnum {
        case recorder

        static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Whim screen")
        static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [.recorder: "Recorder"]
    }

    #if !WHIM_WIDGET_EXTENSION
    @MainActor func perform() async throws -> some IntentResult {
        WatchRecordRequest.shared.submit()
        return .result()
    }
    #endif
}
#endif

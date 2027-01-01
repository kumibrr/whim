import AppIntents
import SwiftUI
import WidgetKit

@available(watchOS 26.0, *)
struct RecordWhimControl: ControlWidget {
    #if os(watchOS)
    let action = OpenWatchRecorderIntent()
    private let purpose: LocalizedStringResource = "Open the recorder and start a Recording Session in Whim."
    #else
    // watchOS also offers this control on a paired Watch, because it does not open the iPhone app.
    let action: RecordWhimIntent
    init() { self.action = RecordWhimIntent() }
    init(action: RecordWhimIntent) { self.action = action }
    private let purpose: LocalizedStringResource = "Start a voice Note without opening Whim, or stop and send the active recording."
    #endif

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "app.whim.record") {
            ControlWidgetButton(action: action) { RecordWhimControlLabel.content }
        }
        .displayName("Record a Whim")
        .description(purpose)
    }
}

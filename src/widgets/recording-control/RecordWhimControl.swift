import AppIntents
import SwiftUI
import WidgetKit

@available(watchOS 26.0, *)
struct RecordWhimControl: ControlWidget {
    #if os(watchOS)
    let action = OpenWatchRecorderIntent()
    private let purpose: LocalizedStringResource = "Open the recorder and start a Recording Session in Whim."
    #else
    let action: OpenIPhoneRecorderIntent
    init() { self.action = OpenIPhoneRecorderIntent() }
    init(action: OpenIPhoneRecorderIntent) { self.action = action }
    private let purpose: LocalizedStringResource = "Open Whim and start a voice Note, or stop and send the active recording."
    #endif

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "app.whim.record") {
            ControlWidgetButton(action: action) { RecordWhimControlLabel.content }
        }
        .displayName("Record a Whim")
        .description(purpose)
    }
}

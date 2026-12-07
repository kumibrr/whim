import SwiftUI
import WhimCore
import WidgetKit

@main struct WhimWidgetsBundle: WidgetBundle {
    init() { GlitchTipReporter.shared.configure() }
    var body: some Widget {
        #if os(iOS)
        WhimLiveActivity()
        RecordWhimControl()
        #else
        WhimComplication()
        if #available(watchOS 26.0, *) {
            RecordWhimControl()
        }
        #endif
    }
}

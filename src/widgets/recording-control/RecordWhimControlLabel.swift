import SwiftUI

enum RecordWhimControlLabel {
    static let symbolName = "whim.small.symbol"

    @MainActor static var content: Label<Text, Image> {
        Label("Record a Whim", image: symbolName)
    }
}

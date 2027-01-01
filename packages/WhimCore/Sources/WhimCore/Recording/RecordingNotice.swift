import Foundation
import UserNotifications

/// What to tell someone who pressed a record button while Whim is not on the screen.
public enum RecordingNotice: Sendable, Equatable {
    case notStarted, needsMicrophone

    var title: String { "Whim recording problem" }
    var body: String {
        switch self {
        case .notStarted: "The recording could not start or stop. Open Whim to check."
        case .needsMicrophone: "Open Whim to allow microphone access."
        }
    }
}

public protocol RecordingNoticeShowing: Sendable {
    func show(_ notice: RecordingNotice) async
    func clear() async
}

/// iOS shows these only if notifications are allowed and Whim is not in front.
public struct RecordingNoticeAdapter: RecordingNoticeShowing {
    private static let identifier = "whim-recording-notice"
    public init() {}

    public func show(_ notice: RecordingNotice) async {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        content.interruptionLevel = .active
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: Self.identifier, content: content, trigger: nil))
    }

    public func clear() async {
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.identifier])
    }
}

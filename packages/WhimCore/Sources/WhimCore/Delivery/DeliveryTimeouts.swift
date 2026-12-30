import Foundation

public enum DeliveryTimeouts {
    /// Without progress. A phone on a weak connection can pause during a long upload.
    public static let request: TimeInterval = 60
    /// An hour of audio is about 13 MB.
    public static let resource: TimeInterval = 600
    public static let lease: TimeInterval = resource + 15
    public static let scheduledOperationRetry: TimeInterval = 5
    public static let maximumScheduledOperationAttempts = 3
    public static let maximumErrorExcerptBytes = 4 * 1_024
}

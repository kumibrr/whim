import Foundation

public struct NoteID: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: UUID

    public init(rawValue: UUID) {
        self.rawValue = rawValue
    }

    public init() {
        self.init(rawValue: UUID())
    }
}

public enum CaptureSource: String, Codable, Sendable {
    case iphone
    case appleWatch = "apple_watch"
}

public enum TitleSource: String, Codable, Sendable {
    case transcription
    case timestamp
    case recovered
}

public enum CaptureOutcome: String, Codable, Sendable {
    case completed
    case interrupted
    case recovered
}

public enum NoteFilter: String, Codable, Sendable {
    case all
    case queued
    case failed
    case sent
}

public struct Note: Codable, Equatable, Sendable {
    public let id: NoteID
    public let recordingSessionID: RecordingSessionID
    public let title: String
    public let titleSource: TitleSource
    public let createdAt: Date
    public let duration: TimeInterval
    public let source: CaptureSource
    public let captureOutcome: CaptureOutcome
    public let requiresReview: Bool
    public let audioURL: URL
    public let workflowID: String
    public let delivery: Delivery
    public let localError: LocalAudioError?
    public let audioExpiredAt: Date?
    public let audioSynchronization: AudioSynchronization?
    public let audioSynchronizationRetries: [AudioSynchronizationRetry]?

    var allowsLocalPlayback: Bool { localError == nil && audioExpiredAt == nil && audioSynchronization == nil }
    public var isDeliveryEligible: Bool { audioSynchronization == nil && !requiresReview && localError == nil && delivery.receipt == nil }
    var canResumeAutomaticDelivery: Bool {
        guard isDeliveryEligible else { return false }
        let status = delivery.status
        return status == .queued || status == .sending
    }

    public init(
        id: NoteID,
        recordingSessionID: RecordingSessionID,
        title: String,
        titleSource: TitleSource,
        createdAt: Date,
        duration: TimeInterval,
        source: CaptureSource,
        captureOutcome: CaptureOutcome,
        requiresReview: Bool,
        audioURL: URL,
        workflowID: String = WorkflowDefinition.default.id,
        delivery: Delivery = .pending,
        localError: LocalAudioError? = nil,
        audioExpiredAt: Date? = nil,
        audioSynchronization: AudioSynchronization? = nil,
        audioSynchronizationRetries: [AudioSynchronizationRetry]? = nil
    ) {
        self.id = id
        self.recordingSessionID = recordingSessionID
        self.title = title
        self.titleSource = titleSource
        self.createdAt = createdAt
        self.duration = duration
        self.source = source
        self.captureOutcome = captureOutcome
        self.requiresReview = requiresReview
        self.audioURL = audioURL
        self.workflowID = workflowID
        self.delivery = delivery
        self.localError = localError
        self.audioExpiredAt = audioExpiredAt
        self.audioSynchronization = audioSynchronization
        self.audioSynchronizationRetries = audioSynchronizationRetries
    }
}

public struct FinalizedRecording: Codable, Equatable, Sendable {
    public let id: NoteID
    public let recordingSessionID: RecordingSessionID
    public let title: String
    public let titleSource: TitleSource
    public let createdAt: Date
    public let duration: TimeInterval
    public let source: CaptureSource
    public let captureOutcome: CaptureOutcome
    public let requiresReview: Bool
    public let audioURL: URL

    public init(
        id: NoteID,
        recordingSessionID: RecordingSessionID,
        title: String,
        titleSource: TitleSource,
        createdAt: Date,
        duration: TimeInterval,
        source: CaptureSource,
        captureOutcome: CaptureOutcome,
        requiresReview: Bool,
        audioURL: URL
    ) {
        self.id = id
        self.recordingSessionID = recordingSessionID
        self.title = title
        self.titleSource = titleSource
        self.createdAt = createdAt
        self.duration = duration
        self.source = source
        self.captureOutcome = captureOutcome
        self.requiresReview = requiresReview
        self.audioURL = audioURL
    }
}

public struct NoteProjection: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let id: NoteID
    public let title: String
    public let createdAt: Date
    public let duration: TimeInterval
    public let source: CaptureSource
    public let status: DeliveryStatus
    public let requiresReview: Bool
    public let hasLocalAudio: Bool
    public let localError: LocalAudioError?
    public let workflowError: DeliveryWorkflowError?
    public let audioSynchronization: AudioSynchronization?

    public init(note: Note, hasLocalAudio: Bool = true) {
        schemaVersion = WhimCoreVersion.schema
        id = note.id
        title = note.title
        createdAt = note.createdAt
        duration = note.duration
        source = note.source
        status = note.localError != nil && note.delivery.receipt == nil ? .failed : note.delivery.status
        requiresReview = note.requiresReview
        self.hasLocalAudio = hasLocalAudio && note.allowsLocalPlayback
        audioSynchronization = note.audioSynchronization
        localError = note.localError
        workflowError = note.delivery.workflowError
    }

    public func matches(_ filter: NoteFilter) -> Bool {
        if filter == .all || filter.rawValue == status.rawValue { return true }
        if filter == .failed { return audioSynchronization?.status == .failed }
        if filter == .queued, let synchronization = audioSynchronization { return synchronization.status != .failed }
        return false
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, id, title, createdAt, durationSeconds, source, status
        case requiresReview, hasLocalAudio, localError, workflowError, audioSynchronization
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        let rawID = try values.decode(String.self, forKey: .id)
        guard let uuid = UUID(uuidString: rawID) else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: values, debugDescription: "Invalid Note ID")
        }
        id = NoteID(rawValue: uuid)
        title = try values.decode(String.self, forKey: .title)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        duration = try values.decode(TimeInterval.self, forKey: .durationSeconds)
        source = try values.decode(CaptureSource.self, forKey: .source)
        status = try values.decode(DeliveryStatus.self, forKey: .status)
        requiresReview = try values.decode(Bool.self, forKey: .requiresReview)
        hasLocalAudio = try values.decode(Bool.self, forKey: .hasLocalAudio)
        localError = try values.decodeIfPresent(LocalAudioError.self, forKey: .localError)
        workflowError = try values.decodeIfPresent(DeliveryWorkflowError.self, forKey: .workflowError)
        audioSynchronization = try values.decodeIfPresent(AudioSynchronization.self, forKey: .audioSynchronization)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(id.rawValue.uuidString.lowercased(), forKey: .id)
        try values.encode(title, forKey: .title); try values.encode(createdAt, forKey: .createdAt)
        try values.encode(duration, forKey: .durationSeconds); try values.encode(source, forKey: .source)
        try values.encode(status, forKey: .status); try values.encode(requiresReview, forKey: .requiresReview)
        try values.encode(hasLocalAudio, forKey: .hasLocalAudio)
        try values.encode(localError, forKey: .localError)
        try values.encode(workflowError, forKey: .workflowError)
        try values.encodeIfPresent(audioSynchronization, forKey: .audioSynchronization)
    }
}

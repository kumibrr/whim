import Foundation

public enum LeaseKind: String, Codable, Sendable {
    case delivery
    case titleEnrichment = "title_enrichment"
}

public protocol WhimStore: Sendable {
    func saveConfigurationTestError(_ error: WebhookErrorProjection) async throws
    func configurationTestErrors() async throws -> [WebhookErrorProjection]
    func webhookErrors() async throws -> [WebhookErrorProjection]
    /// Persist intentional expiry before unlinking audio; never expires an unsent Note.
    func markAudioExpired(noteID: NoteID, at date: Date) async throws -> Bool
    /// Record completion after the audio file has been removed and the directory has been synced.
    func markAudioCleanupCompleted(noteID: NoteID) async throws
    func retentionNoteIDs() async throws -> [NoteID]
    func audioRecoveryNoteIDs() async throws -> [NoteID]
    func localAudioState(noteID: NoteID) async throws -> (url: URL, expired: Bool, verifiedVersion: Data?)?
    func cachedAudioWaveform(noteID: NoteID) async throws -> Data?
    func recordCachedAudioWaveform(_ waveform: Data, noteID: NoteID) async throws
    func recordVerifiedRecoveryAudio(_ versions: [NoteID: Data]) async throws
    func audioSynchronizationNoteIDs() async throws -> [NoteID]
    func outgoingPeerNoteIDs() async throws -> [NoteID]
    func latestConfigurationRevision() async throws -> ConfigurationRevision?
    func reset() async throws
    func recordLocalError(_ error: LocalAudioError, noteID: NoteID) async throws
    func saveRecoveryError(_ recording: FinalizedRecording, error: LocalAudioError) async throws
    func send(noteID: NoteID) async throws
    func saveRecordingSession(_ session: RecordingSession) async throws
    func recordingSessions() async throws -> [RecordingSession]
    func discardRecordingSession(sessionID: RecordingSessionID) async throws
    func recordSessionError(_ error: LocalAudioError, sessionID: RecordingSessionID) async throws
    /// Persist deletion before removing audio, so recovery cannot resurrect a remaining file.
    func delete(noteID: NoteID) async throws
    func acknowledgeDeletion(noteID: NoteID, endpoint: AttemptDevice) async throws
    func deletions() async throws -> [DeletionTombstone]
    func saveConfigurationRevision(_ revision: ConfigurationRevision) async throws
    func configurationRevision(for noteID: NoteID) async throws -> ConfigurationRevision?
    func note(id: NoteID) async throws -> Note?
    func noteWithDeliveryAttempts(id: NoteID) async throws -> (note: Note, attempts: [Attempt])?
    func deliveryAttempts(noteID: NoteID) async throws -> [Attempt]
    func listNotes(filter: NoteFilter) async throws -> [NoteProjection]
    func recentNotes(limit: Int) async throws -> [NoteProjection]
    func unsentNoteProjections() async throws -> [NoteProjection]
    func automaticDeliveryNotes() async throws -> [Note]
    func saveFinalized(_ finalized: FinalizedRecording) async throws -> Note
    /// Metadata is durable, but playable audio has not yet arrived on this device.
    func savePendingPeerNote(_ recording: FinalizedRecording) async throws -> Note
    func setAudioSynchronization(_ value: AudioSynchronization?, noteID: NoteID) async throws
    func replaceAudioSynchronization(_ expected: AudioSynchronization, with value: AudioSynchronization, noteID: NoteID) async throws -> Bool
    func updateTitle(noteID: NoteID, title: String, source: TitleSource) async throws
    func apply(_ event: DeliveryEvent, to noteID: NoteID) async throws -> Delivery
    func acquireLease(
        _ kind: LeaseKind,
        noteID: NoteID,
        owner: UUID,
        until: Date
    ) async throws -> Bool
    func releaseLease(_ kind: LeaseKind, noteID: NoteID, owner: UUID) async throws
    func beginRetryCycle(noteID: NoteID) async throws -> Bool
    func markExhaustionNotified(noteID: NoteID, retryCycle: Int) async throws -> Bool
}

public extension WhimStore {
    func recentNotes(limit: Int) async throws -> [NoteProjection] {
        guard limit > 0 else { return [] }
        return Array(try await listNotes(filter: .all).prefix(limit))
    }
    func unsentNoteProjections() async throws -> [NoteProjection] {
        try await listNotes(filter: .all).filter { $0.status != .sent }
    }
    func saveConfigurationTestError(_ error: WebhookErrorProjection) async throws { throw WhimStoreError.unsupportedOperation }
    func configurationTestErrors() async throws -> [WebhookErrorProjection] { [] }
    func webhookErrors() async throws -> [WebhookErrorProjection] {
        var errors = try await configurationTestErrors()
        for summary in try await listNotes(filter: .all) {
            guard let note = try await note(id: summary.id) else { continue }
            errors += note.delivery.failedAttempts.map { WebhookErrorProjection(note: note, failure: $0) }
        }
        return errors
    }
    func savePendingPeerNote(_ recording: FinalizedRecording) async throws -> Note { throw WhimStoreError.unsupportedOperation }
    func setAudioSynchronization(_ value: AudioSynchronization?, noteID: NoteID) async throws { throw WhimStoreError.unsupportedOperation }
    func replaceAudioSynchronization(_ expected: AudioSynchronization, with value: AudioSynchronization, noteID: NoteID) async throws -> Bool { throw WhimStoreError.unsupportedOperation }
    func markAudioExpired(noteID: NoteID, at date: Date) async throws -> Bool { throw WhimStoreError.unsupportedOperation }
    func markAudioCleanupCompleted(noteID: NoteID) async throws {}
    func retentionNoteIDs() async throws -> [NoteID] { try await listNotes(filter: .sent).map(\.id) }
    func audioRecoveryNoteIDs() async throws -> [NoteID] { try await listNotes(filter: .all).map(\.id) }
    func localAudioState(noteID: NoteID) async throws -> (url: URL, expired: Bool, verifiedVersion: Data?)? {
        guard let note = try await note(id: noteID), note.localError == nil, note.audioSynchronization == nil else { return nil }
        return (note.audioURL, note.audioExpiredAt != nil, nil)
    }
    func recordVerifiedRecoveryAudio(_ versions: [NoteID: Data]) async throws {}
    func cachedAudioWaveform(noteID: NoteID) async throws -> Data? { nil }
    func recordCachedAudioWaveform(_ waveform: Data, noteID: NoteID) async throws {}
    func audioSynchronizationNoteIDs() async throws -> [NoteID] {
        try await listNotes(filter: .all).compactMap { $0.audioSynchronization == nil ? nil : $0.id }
    }
    func outgoingPeerNoteIDs() async throws -> [NoteID] {
        try await listNotes(filter: .all).compactMap { $0.audioSynchronization == nil ? $0.id : nil }
    }
    func latestConfigurationRevision() async throws -> ConfigurationRevision? { nil }
    func reset() async throws { throw WhimStoreError.unsupportedOperation }
    func noteWithDeliveryAttempts(id: NoteID) async throws -> (note: Note, attempts: [Attempt])? {
        guard let note = try await note(id: id) else { return nil }
        return (note, try await deliveryAttempts(noteID: id))
    }
    func deliveryAttempts(noteID: NoteID) async throws -> [Attempt] {
        guard let note = try await note(id: noteID) else { return [] }
        let values = note.delivery.activeAttempts + note.delivery.failedAttempts.map(\.attempt)
        var seen = Set<AttemptID>()
        return values.filter { seen.insert($0.id).inserted }
    }
    func automaticDeliveryNotes() async throws -> [Note] {
        var candidates: [Note] = []
        for projection in try await listNotes(filter: .all)
            where !projection.requiresReview && (projection.status == .queued || projection.status == .sending) {
            if let note = try await note(id: projection.id), note.canResumeAutomaticDelivery { candidates.append(note) }
        }
        return candidates
    }
    func beginRetryCycle(noteID: NoteID) async throws -> Bool { false }
    func markExhaustionNotified(noteID: NoteID, retryCycle: Int) async throws -> Bool { true }
}

public enum LocalAudioError: String, Codable, Sendable {
    case storageFull, unreadable, missing, durabilityFailure
}

public struct RecordingSession: Codable, Equatable, Sendable {
    public let id: RecordingSessionID
    public let noteID: NoteID
    public let createdAt: Date
    public let source: CaptureSource
    public internal(set) var localError: LocalAudioError?

    public init(id: RecordingSessionID, noteID: NoteID, createdAt: Date, source: CaptureSource) {
        self.id = id
        self.noteID = noteID
        self.createdAt = createdAt
        self.source = source
    }
}

public struct DeletionTombstone: Equatable, Sendable {
    public let noteID: NoteID
    public let recordingSessionID: RecordingSessionID?
    public let acknowledgedEndpoints: [AttemptDevice]
}

/// Non-secret revision facts. Full configuration and credentials belong to the configuration/Keychain adapter.
public struct ConfigurationRevision: Codable, Equatable, Sendable {
    public let id: ConfigurationRevisionID
    public let changedAt: Date
    public let endpoint: SanitizedEndpoint

    public init(id: ConfigurationRevisionID, changedAt: Date, endpoint: SanitizedEndpoint) {
        self.id = id
        self.changedAt = changedAt
        self.endpoint = endpoint
    }
}

import Foundation

/// Recovers prior audio while ownership locks exclude any active writer.
public struct RecoveryScanner: Sendable {
    private let store: any WhimStore
    private let files: any AudioFileManaging
    private let source: CaptureSource

    public init(store: any WhimStore, files: any AudioFileManaging, source: CaptureSource = .iphone) {
        self.store = store
        self.files = files
        self.source = source
    }

    public struct Inventory: Sendable {
        let deletions: [DeletionTombstone]
        let notes: [NoteID]
        let durable: [NoteID]
        let sessions: [RecordingSession]
        let safetyCopies: [RecordingSessionID]
    }

    /// Metadata only. Capture may proceed while this candidate set is collected.
    /// Scanning claims ownership and rechecks persisted state before recovering each candidate.
    public func inventory() async throws -> Inventory {
        // A session is stored before its files exist, so listing the files first never misses a new session.
        let safetyCopies = try files.safetyCopySessionIDs()
        let deletions = try await store.deletions()
        let sessions = try await store.recordingSessions()
        let notes = try await store.audioRecoveryNoteIDs()
        return try Inventory(deletions: deletions, notes: notes,
            durable: files.durableNoteIDs(), sessions: sessions, safetyCopies: safetyCopies)
    }

    public func scan() async throws { try await scan(inventory()) }

    public func scan(_ inventory: Inventory) async throws {
        for deletion in inventory.deletions {
            try Task.checkCancellation()
            guard let ownership = try files.claimOwnership(noteID: deletion.noteID) else { continue }
            defer { withExtendedLifetime(ownership) {} }
            try files.delete(noteID: deletion.noteID)
            if let sessionID = deletion.recordingSessionID { try files.deleteTemporary(sessionID: sessionID) }
        }
        var verifiedVersions: [NoteID: Data] = [:]
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        for id in inventory.notes {
            try Task.checkCancellation()
            guard let ownership = try files.claimOwnership(noteID: id) else { continue }
            defer { withExtendedLifetime(ownership) {} }
            guard let audio = try await store.localAudioState(noteID: id) else { continue }
            if audio.expired {
                try await finishExpiry(of: id)
                continue
            }
            let version = ReadableAudioVersion.read(at: audio.url)
            if let version, version.matchesStoredValidation(audio.verifiedVersion, decoder: decoder) { continue }
            if let error = files.audioError(at: audio.url) {
                try await store.recordLocalError(error, noteID: id)
            } else if let version, ReadableAudioVersion.read(at: audio.url) == version {
                verifiedVersions[id] = try? encoder.encode(version)
            }
        }
        // Previously verified audio still works if storing the cache is interrupted.
        if !verifiedVersions.isEmpty { try? await store.recordVerifiedRecoveryAudio(verifiedVersions) }
        let deleted = Set(try await store.deletions().map(\.noteID))
        let knownNotes = Set(inventory.notes)
        for noteID in inventory.durable where !deleted.contains(noteID) && !knownNotes.contains(noteID) {
            try Task.checkCancellation()
            guard let ownership = try files.claimOwnership(noteID: noteID) else { continue }
            defer { withExtendedLifetime(ownership) {} }
            if let note = try await store.note(id: noteID) {
                // A file can still be present for an expiry that was already recorded as complete.
                if note.audioExpiredAt != nil, note.localError == nil, note.audioSynchronization == nil {
                    try await finishExpiry(of: noteID)
                }
                continue
            }
            let existingSession = inventory.sessions.first { $0.noteID == noteID }
            let audio: FinalizedAudio
            do {
                guard let durableAudio = try files.durableAudio(noteID: noteID) else {
                    try await saveDurableRecoveryError(noteID: noteID, session: existingSession)
                    continue
                }
                audio = durableAudio
            } catch {
                try await saveDurableRecoveryError(noteID: noteID, session: existingSession)
                continue
            }
            let session = existingSession ?? RecordingSession(
                id: RecordingSessionID(rawValue: noteID.rawValue), noteID: noteID, createdAt: audio.createdAt, source: source)
            _ = try await store.saveFinalized(FinalizedRecording(id: noteID, recordingSessionID: session.id,
                title: "Recovered recording", titleSource: .recovered, createdAt: session.createdAt,
                duration: audio.duration, source: session.source, captureOutcome: .recovered, requiresReview: true, audioURL: audio.url))
            // The Note is safe now. A copy that survives this is removed by the next scan.
            try? files.deleteTemporary(sessionID: session.id)
        }
        let knownSessions = Set(inventory.sessions.map(\.id))
        for sessionID in inventory.safetyCopies where !knownSessions.contains(sessionID) {
            try? files.deleteTemporary(sessionID: sessionID)
        }
        for session in inventory.sessions where !deleted.contains(session.noteID) {
            try Task.checkCancellation()
            guard let ownership = try files.claimOwnership(noteID: session.noteID) else { continue }
            defer { withExtendedLifetime(ownership) {} }
            // Another recovery or a live writer may have finalized since inventory creation.
            guard try await store.note(id: session.noteID) == nil,
                  try await store.recordingSessions().contains(where: { $0.id == session.id }) else { continue }
            do {
                guard try files.playablePartial(sessionID: session.id) != nil else {
                    let url = try files.temporaryURL(for: session.id)
                    try await saveRecoveryError(session: session, url: url, error: files.audioError(at: url) ?? .unreadable)
                    continue
                }
            } catch where error is RecordingSafetyCopyError || error is POSIXError {
                // The audio may still be there, for example when the disk is full. Try again at the next launch.
                continue
            } catch {
                try await saveRecoveryError(session: session, url: files.temporaryURL(for: session.id), error: .unreadable)
                continue
            }
            let audio = try files.finalize(sessionID: session.id, noteID: session.noteID)
            _ = try await store.saveFinalized(FinalizedRecording(id: session.noteID, recordingSessionID: session.id,
                title: "Recovered recording", titleSource: .recovered, createdAt: session.createdAt,
                duration: audio.duration, source: session.source, captureOutcome: .recovered, requiresReview: true, audioURL: audio.url))
            // The Note is safe now. A copy that survives this is removed by the next scan.
            try? files.deleteTemporary(sessionID: session.id)
        }
    }

    private func finishExpiry(of noteID: NoteID) async throws {
        try files.delete(noteID: noteID)
        try? await store.markAudioCleanupCompleted(noteID: noteID)
    }

    private func saveDurableRecoveryError(noteID: NoteID, session: RecordingSession?) async throws {
        let url = files.audioURL(for: noteID)
        let recoveredSession = session ?? RecordingSession(
            id: RecordingSessionID(rawValue: noteID.rawValue), noteID: noteID, createdAt: Date(), source: source)
        try await saveRecoveryError(
            session: recoveredSession,
            url: url,
            error: files.audioError(at: url) ?? .durabilityFailure
        )
    }

    private func saveRecoveryError(session: RecordingSession, url: URL, error: LocalAudioError) async throws {
        try await store.saveRecoveryError(FinalizedRecording(id: session.noteID, recordingSessionID: session.id,
            title: "Recovered recording", titleSource: .recovered, createdAt: session.createdAt,
            duration: 0, source: session.source, captureOutcome: .recovered, requiresReview: true,
            audioURL: url), error: error)
    }
}

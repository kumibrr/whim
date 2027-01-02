import Foundation
import GRDB

public enum WhimStoreError: Error { case missingNote, deletedNote, notEligible, invalidEvent, unsupportedOperation }

public actor SQLiteWhimStore: WhimStore {
    private let database: GuardedDatabase
    private let now: @Sendable () -> Date
    private var isConnected = true

    init(database: DatabaseQueue, now: @escaping @Sendable () -> Date, suspension: SuspensionGuard = .shared) {
        self.database = GuardedDatabase(database, suspension: suspension)
        self.now = now
    }

    public static func open(at url: URL, now: @escaping @Sendable () -> Date = { Date() }) throws -> SQLiteWhimStore {
        try open(at: url, now: now, suspension: .shared)
    }

    static func open(at url: URL, now: @escaping @Sendable () -> Date = { Date() }, suspension: SuspensionGuard) throws -> SQLiteWhimStore {
        suspension.begin(); defer { suspension.end() }
        var configuration = Configuration()
        configuration.busyMode = .timeout(5)
        let queue = try DatabaseQueue(path: url.path, configuration: configuration)
        try WhimDatabaseMigrator.migrate(queue)
        return SQLiteWhimStore(database: queue, now: now, suspension: suspension)
    }

    public func note(id: NoteID) async throws -> Note? {
        let time = now(), connected = isConnected
        return try await database.read { db in try Self.readNote(id: id, db: db, time: time, connected: connected) }
    }

    public func noteWithDeliveryAttempts(id: NoteID) async throws -> (note: Note, attempts: [Attempt])? {
        let time = now(), connected = isConnected
        return try await database.read { db in
            guard let snapshot = try Self.readNoteRows(id: id, db: db, time: time, connected: connected) else { return nil }
            let rows = snapshot.attemptRows.sorted { ($0["attempt_order"] as Int64) < ($1["attempt_order"] as Int64) }
            let decoder = JSONDecoder()
            let attempts = try rows.compactMap { row -> Attempt? in
                guard let metadata: Data = row["metadata"] else { return nil }
                return try decoder.decode(Attempt.self, from: metadata)
            }
            return (snapshot.note, attempts)
        }
    }

    private static let noteColumns = """
        SELECT notes.id, notes.metadata, notes.local_error, notes.audio_expired_at,
               notes.audio_synchronization, notes.audio_synchronization_retries,
               deliveries.retry_cycle, deliveries.workflow_error,
               EXISTS(SELECT 1 FROM leases WHERE leases.note_id = notes.id
                   AND kind = 'delivery' AND expires_at > ?) AS has_execution_lease
        FROM notes LEFT JOIN deliveries ON deliveries.note_id = notes.id
        """

    private static func readNote(id: NoteID, db: Database, time: Date = Date(), connected: Bool = true) throws -> Note? {
        try readNoteRows(id: id, db: db, time: time, connected: connected)?.note
    }

    private static func readNoteRows(id: NoteID, db: Database, time: Date, connected: Bool) throws -> (note: Note, attemptRows: [Row])? {
        let key = id.rawValue.uuidString
        guard let row = try Row.fetchOne(db, sql: noteColumns + " WHERE notes.id = ?",
            arguments: [time.timeIntervalSince1970, key]) else { return nil }
        let configured = try latestRevision(db: db) != nil
        let attempts = try Row.fetchAll(db, sql: "SELECT rowid AS attempt_order, metadata, failure FROM attempts WHERE note_id = ? ORDER BY id", arguments: [key])
        let receipts = try Row.fetchAll(db, sql: "SELECT metadata FROM receipts WHERE note_id = ?", arguments: [key])
        let note = try decodeNote(row, attempts: attempts, receipts: receipts, configured: configured,
            connected: connected, decoder: JSONDecoder())
        return (note, attempts)
    }

    private static func decodeNote(_ row: Row, attempts: [Row], receipts: [Row], configured: Bool,
                                   connected: Bool, decoder: JSONDecoder) throws -> Note {
        let recording = try decoder.decode(FinalizedRecording.self, from: row["metadata"])
        let retryCycle: Int? = row["retry_cycle"]
        let workflowError: String? = row["workflow_error"]
        var delivery = Delivery(hasUsableConfiguration: configured, currentRetryCycle: retryCycle ?? 0,
            workflowError: workflowError.flatMap(DeliveryWorkflowError.init(rawValue:)))
        delivery.isConnected = connected
        delivery.hasExecutionLease = row["has_execution_lease"]
        for attempt in attempts {
            guard let metadata: Data = attempt["metadata"] else { continue }
            if let failure: Data = attempt["failure"] {
                delivery = DeliveryReducer.reduce(delivery, event: .attemptFailed(try decoder.decode(AttemptFailure.self, from: failure)))
            } else {
                delivery = DeliveryReducer.reduce(delivery, event: .attemptStarted(try decoder.decode(Attempt.self, from: metadata)))
            }
        }
        let orderedReceipts = try receipts.map { try decoder.decode(Receipt.self, from: $0["metadata"]) }
            .sorted { ($0.receivedAt, $0.attemptID.rawValue.uuidString) < ($1.receivedAt, $1.attemptID.rawValue.uuidString) }
        for receipt in orderedReceipts { delivery = DeliveryReducer.reduce(delivery, event: .receipt(receipt)) }
        let localError: String? = row["local_error"]
        let expiredAt: Double? = row["audio_expired_at"]
        let synchronization: Data? = row["audio_synchronization"]
        let synchronizationRetries: Data? = row["audio_synchronization_retries"]
        return Note(id: recording.id, recordingSessionID: recording.recordingSessionID,
            title: recording.title, titleSource: recording.titleSource, createdAt: recording.createdAt,
            duration: recording.duration, source: recording.source, captureOutcome: recording.captureOutcome,
            requiresReview: recording.requiresReview, audioURL: recording.audioURL, delivery: delivery,
            localError: localError.flatMap(LocalAudioError.init(rawValue:)),
            audioExpiredAt: expiredAt.map(Date.init(timeIntervalSince1970:)),
            audioSynchronization: try synchronization.map { try decoder.decode(AudioSynchronization.self, from: $0) },
            audioSynchronizationRetries: try synchronizationRetries.map { try decoder.decode([AudioSynchronizationRetry].self, from: $0) })
    }

    public func markAudioExpired(noteID: NoteID, at date: Date) async throws -> Bool {
        try await database.write { db in
            guard let note = try Self.readNote(id: noteID, db: db),
                  note.delivery.receipt != nil, !note.requiresReview else { return false }
            try db.execute(sql: "UPDATE notes SET audio_expired_at = COALESCE(audio_expired_at, ?), audio_waveform = NULL WHERE id = ?",
                arguments: [date.timeIntervalSince1970, noteID.rawValue.uuidString])
            return true
        }
    }

    public func markAudioCleanupCompleted(noteID: NoteID) async throws {
        try await database.write { db in
            try db.execute(sql: "UPDATE notes SET audio_cleanup_completed = 1 WHERE id = ? AND audio_expired_at IS NOT NULL",
                arguments: [noteID.rawValue.uuidString])
        }
    }

    public func retentionNoteIDs() async throws -> [NoteID] {
        try await noteIDs(sql: """
            SELECT id FROM notes
            WHERE audio_cleanup_completed = 0 AND id IN (SELECT note_id FROM receipts)
            ORDER BY created_at DESC, id ASC
            """)
    }

    public func audioRecoveryNoteIDs() async throws -> [NoteID] {
        try await noteIDs(sql: "SELECT id FROM notes WHERE audio_cleanup_completed = 0 ORDER BY created_at DESC, id ASC")
    }

    public func localAudioState(noteID: NoteID) async throws -> (url: URL, expired: Bool, verifiedVersion: Data?)? {
        try await database.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT metadata, local_error, audio_expired_at IS NOT NULL AS expired, audio_validation_version
                FROM notes WHERE id = ? AND audio_synchronization IS NULL
                """, arguments: [noteID.rawValue.uuidString]) else { return nil }
            let localError: String? = row["local_error"]
            guard localError.flatMap(LocalAudioError.init(rawValue:)) == nil else { return nil }
            let audio = try JSONDecoder().decode(FinalizedRecording.self, from: row["metadata"])
            return (audio.audioURL, row["expired"], row["audio_validation_version"])
        }
    }

    public func recordVerifiedRecoveryAudio(_ versions: [NoteID: Data]) async throws {
        guard !versions.isEmpty else { return }
        try await database.write { db in
            let update = try db.makeStatement(sql: """
                UPDATE notes SET audio_validation_version = ?
                WHERE id = ? AND local_error IS NULL AND audio_expired_at IS NULL AND audio_synchronization IS NULL
                """)
            for (id, version) in versions {
                try update.execute(arguments: [version, id.rawValue.uuidString])
            }
        }
    }

    public func cachedAudioWaveform(noteID: NoteID) async throws -> Data? {
        try await database.read { db in
            try Data.fetchOne(db, sql: """
                SELECT audio_waveform FROM notes
                WHERE id = ? AND local_error IS NULL AND audio_expired_at IS NULL AND audio_synchronization IS NULL
                """, arguments: [noteID.rawValue.uuidString])
        }
    }

    public func recordCachedAudioWaveform(_ waveform: Data, noteID: NoteID) async throws {
        try await database.write { db in
            try db.execute(sql: """
                UPDATE notes SET audio_waveform = ?
                WHERE id = ? AND local_error IS NULL AND audio_expired_at IS NULL AND audio_synchronization IS NULL
                """, arguments: [waveform, noteID.rawValue.uuidString])
        }
    }

    public func audioSynchronizationNoteIDs() async throws -> [NoteID] {
        try await noteIDs(sql: "SELECT id FROM notes WHERE audio_synchronization IS NOT NULL ORDER BY created_at DESC, id ASC")
    }

    public func outgoingPeerNoteIDs() async throws -> [NoteID] {
        try await noteIDs(sql: "SELECT id FROM notes WHERE audio_synchronization IS NULL ORDER BY created_at DESC, id ASC")
    }

    private func noteIDs(sql: String) async throws -> [NoteID] {
        try await database.read { db in
            try String.fetchAll(db, sql: sql).map { id in
                guard let uuid = UUID(uuidString: id) else { throw WhimStoreError.invalidEvent }
                return NoteID(rawValue: uuid)
            }
        }
    }

    public func saveFinalized(_ finalized: FinalizedRecording) async throws -> Note {
        try await database.write { db in
            try Self.insertFinalized(finalized, db: db)
        }
    }

    public func savePendingPeerNote(_ recording: FinalizedRecording) async throws -> Note {
        try await database.write { db in
            try Self.insertFinalized(recording, synchronization: .init(), db: db)
        }
    }

    public func setAudioSynchronization(_ value: AudioSynchronization?, noteID: NoteID) async throws {
        let time = now()
        try await database.write { db in
            let previous = try Data.fetchOne(db, sql: "SELECT audio_synchronization FROM notes WHERE id = ?", arguments: [noteID.rawValue.uuidString])
                .map { try JSONDecoder().decode(AudioSynchronization.self, from: $0) }
            try Self.writeAudioSynchronization(value, replacing: previous, noteID: noteID, at: time, db: db)
        }
    }

    public func replaceAudioSynchronization(_ expected: AudioSynchronization, with value: AudioSynchronization, noteID: NoteID) async throws -> Bool {
        let time = now()
        return try await database.write { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT audio_synchronization FROM notes WHERE id = ?", arguments: [noteID.rawValue.uuidString]),
                  try JSONDecoder().decode(AudioSynchronization.self, from: data) == expected else { return false }
            try Self.writeAudioSynchronization(value, replacing: expected, noteID: noteID, at: time, db: db)
            return true
        }
    }

    private static func writeAudioSynchronization(_ value: AudioSynchronization?, replacing previous: AudioSynchronization?,
                                                  noteID: NoteID, at time: Date, db: Database) throws {
        var retries = try Data.fetchOne(db, sql: "SELECT audio_synchronization_retries FROM notes WHERE id = ?", arguments: [noteID.rawValue.uuidString])
            .map { try JSONDecoder().decode([AudioSynchronizationRetry].self, from: $0) } ?? []
        if let requestID = previous?.requestID,
           let index = retries.firstIndex(where: { $0.id == requestID && $0.outcome == .waiting }),
           value?.requestID != requestID {
            if value == nil { retries[index].outcome = .synced }
            else if value?.status == .failed || (value?.transferCount ?? 0) > (previous?.transferCount ?? 0) {
                retries[index].outcome = .failed
                retries[index].failure = value?.lastFailure
            } else { retries[index].outcome = .superseded }
            if retries[index].failure == nil, let failure = previous?.lastFailure,
               failure.requestID == requestID { retries[index].failure = failure }
            retries[index].completedAt = time
        }
        if let requestID = value?.requestID, !retries.contains(where: { $0.id == requestID }) {
            retries.append(.init(id: requestID, startedAt: time))
        }
        try db.execute(sql: "UPDATE notes SET audio_synchronization = ?, audio_synchronization_retries = ? WHERE id = ?",
            arguments: [try value.map { try JSONEncoder().encode($0) }, try JSONEncoder().encode(retries), noteID.rawValue.uuidString])
    }

    private static func insertFinalized(_ finalized: FinalizedRecording, synchronization: AudioSynchronization? = nil, db: Database) throws -> Note {
        guard try !Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM tombstones WHERE note_id = ?)", arguments: [finalized.id.rawValue.uuidString])! else { throw WhimStoreError.deletedNote }
        if let existing = try Self.readNote(id: finalized.id, db: db) { return existing }
        try db.execute(sql: "INSERT INTO notes (id, session_id, created_at, metadata, audio_synchronization) VALUES (?, ?, ?, ?, ?)", arguments: [
            finalized.id.rawValue.uuidString, finalized.recordingSessionID.rawValue.uuidString,
            finalized.createdAt.timeIntervalSince1970, try JSONEncoder().encode(finalized),
            try synchronization.map { try JSONEncoder().encode($0) },
        ])
        try db.execute(sql: "INSERT INTO deliveries (note_id) VALUES (?)", arguments: [finalized.id.rawValue.uuidString])
        for step in WorkflowDefinition.default.steps {
            try db.execute(sql: "INSERT INTO workflow_steps (note_id, step_id) VALUES (?, ?)", arguments: [finalized.id.rawValue.uuidString, step.id])
        }
        try db.execute(sql: "DELETE FROM recording_sessions WHERE id = ?", arguments: [finalized.recordingSessionID.rawValue.uuidString])
        return try Self.readNote(id: finalized.id, db: db)!
    }

    public func saveRecoveryError(_ recording: FinalizedRecording, error: LocalAudioError) async throws {
        try await database.write { db in
            _ = try Self.insertFinalized(recording, db: db)
            try db.execute(sql: "UPDATE notes SET local_error = ? WHERE id = ?", arguments: [error.rawValue, recording.id.rawValue.uuidString])
        }
    }

    public func recordLocalError(_ error: LocalAudioError, noteID: NoteID) async throws {
        try await database.write { db in
            try db.execute(sql: "UPDATE notes SET local_error = ? WHERE id = ?", arguments: [error.rawValue, noteID.rawValue.uuidString])
        }
    }

    public func delete(noteID: NoteID) async throws {
        try await database.write { db in
            let sessionID = try String.fetchOne(db, sql: "SELECT session_id FROM notes WHERE id = ?", arguments: [noteID.rawValue.uuidString])
            try db.execute(sql: "INSERT OR IGNORE INTO tombstones (note_id, session_id) VALUES (?, ?)", arguments: [noteID.rawValue.uuidString, sessionID])
            try db.execute(sql: "DELETE FROM notes WHERE id = ?", arguments: [noteID.rawValue.uuidString])
        }
    }

    public func saveRecordingSession(_ session: RecordingSession) async throws {
        try await database.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO recording_sessions (id, metadata) VALUES (?, ?)", arguments: [session.id.rawValue.uuidString, try JSONEncoder().encode(session)])
        }
    }

    public func recordingSessions() async throws -> [RecordingSession] {
        try await database.read { db in
            try Data.fetchAll(db, sql: "SELECT metadata FROM recording_sessions ORDER BY id").map { try JSONDecoder().decode(RecordingSession.self, from: $0) }
        }
    }

    public func discardRecordingSession(sessionID: RecordingSessionID) async throws {
        try await database.write { db in
            try db.execute(sql: "DELETE FROM recording_sessions WHERE id = ?", arguments: [sessionID.rawValue.uuidString])
        }
    }

    public func recordSessionError(_ error: LocalAudioError, sessionID: RecordingSessionID) async throws {
        try await database.write { db in
            guard let data = try Data.fetchOne(db, sql: "SELECT metadata FROM recording_sessions WHERE id = ?", arguments: [sessionID.rawValue.uuidString]) else { return }
            var session = try JSONDecoder().decode(RecordingSession.self, from: data)
            session.localError = error
            try db.execute(sql: "UPDATE recording_sessions SET metadata = ? WHERE id = ?", arguments: [try JSONEncoder().encode(session), sessionID.rawValue.uuidString])
        }
    }

    public func acknowledgeDeletion(noteID: NoteID, endpoint: AttemptDevice) async throws {
        try await database.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO tombstone_acknowledgements (note_id, endpoint) VALUES (?, ?)", arguments: [noteID.rawValue.uuidString, endpoint.rawValue])
        }
    }

    public func deletions() async throws -> [DeletionTombstone] {
        try await database.read { db in
            try String.fetchAll(db, sql: "SELECT note_id FROM tombstones ORDER BY note_id").map { id in
                DeletionTombstone(noteID: NoteID(rawValue: UUID(uuidString: id)!),
                    recordingSessionID: try String.fetchOne(db, sql: "SELECT session_id FROM tombstones WHERE note_id = ?", arguments: [id]).flatMap(UUID.init(uuidString:)).map(RecordingSessionID.init(rawValue:)),
                    acknowledgedEndpoints: try String.fetchAll(db, sql: "SELECT endpoint FROM tombstone_acknowledgements WHERE note_id = ? ORDER BY endpoint", arguments: [id]).map { AttemptDevice(rawValue: $0)! })
            }
        }
    }

    private static func latestRevision(db: Database) throws -> ConfigurationRevision? {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM configuration_revisions WHERE known_at IS NOT NULL ORDER BY known_at DESC, id DESC LIMIT 1") else { return nil }
        return ConfigurationRevision(id: ConfigurationRevisionID(rawValue: UUID(uuidString: row["id"])!),
            changedAt: Date(timeIntervalSince1970: row["known_at"]),
            endpoint: try JSONDecoder().decode(SanitizedEndpoint.self, from: row["endpoint"]))
    }

    public func latestConfigurationRevision() async throws -> ConfigurationRevision? {
        try await database.read { db in try Self.latestRevision(db: db) }
    }

    public func deliveryAttempts(noteID: NoteID) async throws -> [Attempt] {
        try await database.read { db in
            try Row.fetchAll(db,
                sql: "SELECT metadata FROM attempts WHERE note_id = ? AND metadata IS NOT NULL ORDER BY rowid",
                arguments: [noteID.rawValue.uuidString]).compactMap { row in
                    guard let metadata: Data = row["metadata"] else { return nil }
                    return try JSONDecoder().decode(Attempt.self, from: metadata)
                }
        }
    }

    public func saveConfigurationTestError(_ error: WebhookErrorProjection) async throws {
        let data = try JSONEncoder().encode(error)
        try await database.write { db in
            try db.execute(sql: "INSERT INTO configuration_test_errors (id, metadata) VALUES (?, ?)", arguments: [error.attemptID, data])
        }
    }

    public func configurationTestErrors() async throws -> [WebhookErrorProjection] {
        try await database.read { db in
            try Self.readConfigurationTestErrors(db, decoder: JSONDecoder())
        }
    }

    private static func readConfigurationTestErrors(_ db: Database, decoder: JSONDecoder) throws -> [WebhookErrorProjection] {
        try Data.fetchAll(db, sql: "SELECT metadata FROM configuration_test_errors").map {
            try decoder.decode(WebhookErrorProjection.self, from: $0)
        }
    }

    public func webhookErrors() async throws -> [WebhookErrorProjection] {
        try await database.read { db in
            let decoder = JSONDecoder()
            let configurationErrors = try Self.readConfigurationTestErrors(db, decoder: decoder)
            let failures = try Row.fetchAll(db, sql: """
                SELECT notes.metadata AS note_metadata, attempts.failure
                FROM attempts JOIN notes ON notes.id = attempts.note_id
                WHERE attempts.failure IS NOT NULL AND attempts.metadata IS NOT NULL
                ORDER BY notes.created_at DESC, notes.id ASC, attempts.id ASC
                """).map { row in
                    let note = try decoder.decode(FinalizedRecording.self, from: row["note_metadata"])
                    let failure = try decoder.decode(AttemptFailure.self, from: row["failure"])
                    return WebhookErrorProjection(noteID: note.id, noteTitle: note.title, failure: failure)
            }
            return configurationErrors + failures
        }
    }

    public func reset() async throws {
        try await database.write { db in
            for table in ["configuration_test_errors", "tombstone_acknowledgements", "tombstones", "leases", "workflow_steps",
                          "receipts", "attempts", "deliveries", "notes", "recording_sessions",
                          "configuration_revisions"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
    }

    public func saveConfigurationRevision(_ revision: ConfigurationRevision) async throws {
        try await database.write { db in
            try db.execute(sql: """
                INSERT INTO configuration_revisions (id, known_at, endpoint) VALUES (?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET known_at = excluded.known_at, endpoint = excluded.endpoint
                WHERE configuration_revisions.known_at IS NULL
                """, arguments: [revision.id.rawValue.uuidString, revision.changedAt.timeIntervalSince1970,
                    try JSONEncoder().encode(Self.sanitized(revision.endpoint))])
        }
    }

    public func configurationRevision(for noteID: NoteID) async throws -> ConfigurationRevision? {
        try await database.read { db in
            guard let note = try Self.readNote(id: noteID, db: db), note.isDeliveryEligible else { return nil }
            return try Self.latestRevision(db: db)
        }
    }

    public func send(noteID: NoteID) async throws {
        try await database.write { db in
            guard let note = try Self.readNote(id: noteID, db: db) else { throw WhimStoreError.missingNote }
            guard note.localError == nil else { throw WhimStoreError.notEligible }
            guard note.requiresReview else { return }
            let recording = FinalizedRecording(id: note.id, recordingSessionID: note.recordingSessionID, title: note.title,
                titleSource: note.titleSource, createdAt: note.createdAt, duration: note.duration, source: note.source,
                captureOutcome: note.captureOutcome, requiresReview: false, audioURL: note.audioURL)
            try db.execute(sql: "UPDATE notes SET metadata = ? WHERE id = ?", arguments: [try JSONEncoder().encode(recording), noteID.rawValue.uuidString])
        }
    }

    public func updateTitle(noteID: NoteID, title: String, source: TitleSource) async throws {
        try await database.write { db in
            guard let note = try Self.readNote(id: noteID, db: db) else { throw WhimStoreError.missingNote }
            let recording = FinalizedRecording(id: note.id, recordingSessionID: note.recordingSessionID,
                title: title, titleSource: source, createdAt: note.createdAt, duration: note.duration,
                source: note.source, captureOutcome: note.captureOutcome, requiresReview: note.requiresReview,
                audioURL: note.audioURL)
            try db.execute(sql: "UPDATE notes SET metadata = ? WHERE id = ?",
                arguments: [try JSONEncoder().encode(recording), noteID.rawValue.uuidString])
        }
    }

    public func listNotes(filter: NoteFilter) async throws -> [NoteProjection] {
        try await readNoteBatch(scope: filter == .failed ? .possibleFailures : .all) { note in
            let projection = NoteProjection(note: note)
            return projection.matches(filter) ? projection : nil
        }
    }

    public func recentNotes(limit: Int) async throws -> [NoteProjection] {
        guard limit > 0 else { return [] }
        return try await readNoteBatch(scope: .recent(limit)) { NoteProjection(note: $0) }
    }

    public func automaticDeliveryNotes() async throws -> [Note] {
        try await readNoteBatch(scope: .unsent) { note in
            note.canResumeAutomaticDelivery ? note : nil
        }
    }

    public func unsentNoteProjections() async throws -> [NoteProjection] {
        try await readNoteBatch(scope: .unsent) { NoteProjection(note: $0) }
    }

    private enum NoteBatchScope: Equatable { case all, recent(Int), unsent, possibleFailures }

    private func readNoteBatch<Result: Sendable>(scope: NoteBatchScope,
        project: @escaping @Sendable (Note) -> Result?) async throws -> [Result] {
        let time = now(), connected = isConnected
        return try await database.read { db in
            // Receipt note IDs are non-null. SQLite can build the lookup once per query.
            let withoutReceipt = "NOT IN (SELECT note_id FROM receipts)"
            let noteScope: String
            let attemptCandidates: String
            let receiptScope: String
            switch scope {
            case .all:
                noteScope = ""; attemptCandidates = "SELECT id FROM notes"; receiptScope = ""
            case .recent(let limit):
                let recent = "SELECT id FROM notes ORDER BY created_at DESC, id ASC LIMIT \(limit)"
                noteScope = " WHERE notes.id IN (\(recent))"
                attemptCandidates = recent
                receiptScope = " WHERE note_id IN (\(recent))"
            case .unsent:
                noteScope = " WHERE notes.id \(withoutReceipt)"
                attemptCandidates = "SELECT id FROM notes"
                receiptScope = ""
            case .possibleFailures:
                // A delivered Note can still need Watch audio. The decoded status
                // remains authoritative for retry cycles and synchronization state.
                noteScope = """
                     WHERE notes.audio_synchronization IS NOT NULL OR (
                         notes.id \(withoutReceipt) AND (
                             notes.local_error IS NOT NULL
                             OR notes.id IN (SELECT note_id FROM deliveries WHERE workflow_error IS NOT NULL)
                             OR notes.id IN (SELECT note_id FROM attempts WHERE failure IS NOT NULL)
                         )
                     )
                    """
                attemptCandidates = "SELECT notes.id FROM notes\(noteScope)"
                receiptScope = " WHERE note_id IN (SELECT id FROM notes WHERE audio_synchronization IS NOT NULL)"
            }
            let rows = try Row.fetchAll(db, sql: Self.noteColumns + noteScope + " ORDER BY notes.created_at DESC, notes.id ASC",
                arguments: [time.timeIntervalSince1970])
            guard !rows.isEmpty else { return [] }
            let configured = try Self.latestRevision(db: db) != nil
            // A Receipt determines the delivered projection. Start from outstanding
            // Notes so the attempt index never visits their delivered neighbors.
            let attempts = try Row.fetchAll(db, sql: """
                SELECT note_id, metadata, failure FROM attempts
                WHERE note_id IN (SELECT id FROM (\(attemptCandidates)) WHERE id \(withoutReceipt))
                ORDER BY id
                """)
            let receipts = scope == .unsent ? [] : try Row.fetchAll(db, sql: "SELECT note_id, metadata FROM receipts" + receiptScope)
            let attemptsByNote = Dictionary(grouping: attempts) { $0["note_id"] as String }
            let receiptsByNote = Dictionary(grouping: receipts) { $0["note_id"] as String }
            let decoder = JSONDecoder()
            return try rows.compactMap { row in
                let id: String = row["id"]
                let note = try Self.decodeNote(row, attempts: attemptsByNote[id] ?? [], receipts: receiptsByNote[id] ?? [],
                    configured: configured, connected: connected, decoder: decoder)
                return project(note)
            }
        }
    }
    public func apply(_ event: DeliveryEvent, to noteID: NoteID) async throws -> Delivery {
        if case .connectivityChanged(let connected) = event { isConnected = connected }
        _ = try await database.write { db in
            guard let note = try Self.readNote(id: noteID, db: db) else { throw WhimStoreError.missingNote }
            switch event {
            case .attemptStarted(let attempt):
                guard attempt.noteID == noteID else { throw WhimStoreError.invalidEvent }
                guard !note.requiresReview, note.localError == nil else { throw WhimStoreError.notEligible }
            case .attemptFailed(let failure):
                guard failure.attempt.noteID == noteID else { throw WhimStoreError.invalidEvent }
            case .receipt(let receipt):
                guard receipt.noteID == noteID else { throw WhimStoreError.invalidEvent }
                if let persistedNoteID = try String.fetchOne(db, sql: "SELECT note_id FROM attempts WHERE id = ?", arguments: [receipt.attemptID.rawValue.uuidString]) {
                    guard persistedNoteID == noteID.rawValue.uuidString else { throw WhimStoreError.invalidEvent }
                } else {
                    try db.execute(sql: "INSERT INTO attempts (id, note_id) VALUES (?, ?)", arguments: [receipt.attemptID.rawValue.uuidString, noteID.rawValue.uuidString])
                }
            default:
                break
            }
            let sanitizedEvent: DeliveryEvent
            switch event {
            case .attemptStarted(let attempt): sanitizedEvent = .attemptStarted(Self.sanitized(attempt))
            case .attemptFailed(let failure):
                sanitizedEvent = .attemptFailed(AttemptFailure(attempt: Self.sanitized(failure.attempt), failedAt: failure.failedAt,
                    reason: failure.reason, retryAfter: failure.retryAfter, responseExcerpt: failure.responseExcerpt))
            default: sanitizedEvent = event
            }
            switch sanitizedEvent {
            case .attemptStarted(let attempt):
                try Self.persist(attempt, noteID: noteID, db: db)
            case .attemptFailed(let failure):
                try Self.persist(failure.attempt, noteID: noteID, db: db)
                try db.execute(sql: "UPDATE attempts SET failure = ? WHERE id = ? AND note_id = ?",
                    arguments: [try JSONEncoder().encode(failure), failure.attempt.id.rawValue.uuidString, noteID.rawValue.uuidString])
            case .workflowFailed(let error):
                try db.execute(sql: "UPDATE deliveries SET workflow_error = ? WHERE note_id = ?",
                    arguments: [error.rawValue, noteID.rawValue.uuidString])
            case .receipt(let receipt):
                try db.execute(sql: "INSERT OR IGNORE INTO receipts (attempt_id, note_id, metadata) VALUES (?, ?, ?)",
                    arguments: [receipt.attemptID.rawValue.uuidString, noteID.rawValue.uuidString, try JSONEncoder().encode(receipt)])
                try db.execute(sql: "UPDATE deliveries SET workflow_error = NULL WHERE note_id = ?",
                    arguments: [noteID.rawValue.uuidString])
            default:
                break
            }
            let reduced = DeliveryReducer.reduce(note.delivery, event: sanitizedEvent)
            for attempt in reduced.activeAttempts + reduced.failedAttempts.map(\.attempt) {
                try Self.persist(attempt, noteID: noteID, db: db)
            }
            for failure in reduced.failedAttempts {
                try db.execute(sql: "UPDATE attempts SET failure = ? WHERE id = ? AND note_id = ?", arguments: [try JSONEncoder().encode(failure), failure.attempt.id.rawValue.uuidString, noteID.rawValue.uuidString])
            }
            if let receipt = reduced.receipt {
                try db.execute(sql: "INSERT OR IGNORE INTO receipts (attempt_id, note_id, metadata) VALUES (?, ?, ?)", arguments: [receipt.attemptID.rawValue.uuidString, noteID.rawValue.uuidString, try JSONEncoder().encode(receipt)])
            }
            return try Self.readNote(id: noteID, db: db)!.delivery
        }
        return try await note(id: noteID)!.delivery
    }

    private static func sanitized(_ attempt: Attempt) -> Attempt {
        return Attempt(id: attempt.id, noteID: attempt.noteID, configurationRevisionID: attempt.configurationRevisionID,
            device: attempt.device, endpoint: Self.sanitized(attempt.endpoint), startedAt: attempt.startedAt,
            retryCycle: attempt.retryCycle)
    }

    private static func sanitized(_ endpoint: SanitizedEndpoint) -> SanitizedEndpoint {
        SanitizedEndpoint(scheme: endpoint.scheme, host: endpoint.host, port: endpoint.port,
            path: String(endpoint.path.prefix { $0 != "?" && $0 != "#" }))
    }

    private static func persist(_ attempt: Attempt, noteID: NoteID, db: Database) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO configuration_revisions (id) VALUES (?)", arguments: [attempt.configurationRevisionID.rawValue.uuidString])
        try db.execute(sql: """
            INSERT INTO attempts (id, note_id, revision_id, metadata) VALUES (?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET revision_id = excluded.revision_id, metadata = excluded.metadata
            WHERE attempts.note_id = excluded.note_id
            """, arguments: [attempt.id.rawValue.uuidString, noteID.rawValue.uuidString,
                attempt.configurationRevisionID.rawValue.uuidString, try JSONEncoder().encode(attempt)])
        guard db.changesCount == 1 else { throw WhimStoreError.invalidEvent }
    }

    public func acquireLease(_ kind: LeaseKind, noteID: NoteID, owner: UUID, until: Date) async throws -> Bool {
        let time = now()
        guard until > time else { return false }
        return try await database.write { db in
            try db.execute(sql: """
                INSERT INTO leases (note_id, kind, owner, expires_at) VALUES (?, ?, ?, ?)
                ON CONFLICT(note_id, kind) DO UPDATE SET owner = excluded.owner, expires_at = excluded.expires_at
                WHERE leases.expires_at <= ? OR leases.owner = excluded.owner
                """, arguments: [noteID.rawValue.uuidString, kind.rawValue, owner.uuidString, until.timeIntervalSince1970, time.timeIntervalSince1970])
            return db.changesCount == 1
        }
    }

    public func releaseLease(_ kind: LeaseKind, noteID: NoteID, owner: UUID) async throws {
        try await database.write { db in
            try db.execute(sql: "DELETE FROM leases WHERE note_id = ? AND kind = ? AND owner = ?", arguments: [noteID.rawValue.uuidString, kind.rawValue, owner.uuidString])
        }
    }

    public func beginRetryCycle(noteID: NoteID) async throws -> Bool {
        try await database.write { db in
            guard let note = try Self.readNote(id: noteID, db: db), note.delivery.receipt == nil,
                  note.delivery.status == .failed else { return false }
            if note.delivery.workflowError != nil {
                // A local workflow error consumed no HTTP Attempt. Clear it so an in-memory known
                // outcome can be committed, or an active Attempt can retain its safety horizon.
                try db.execute(sql: "UPDATE deliveries SET notified_cycle = NULL, workflow_error = NULL WHERE note_id = ?",
                    arguments: [noteID.rawValue.uuidString])
            } else {
                try db.execute(sql: "UPDATE deliveries SET retry_cycle = retry_cycle + 1, notified_cycle = NULL WHERE note_id = ?",
                    arguments: [noteID.rawValue.uuidString])
            }
            return db.changesCount == 1
        }
    }

    public func markExhaustionNotified(noteID: NoteID, retryCycle: Int) async throws -> Bool {
        try await database.write { db in
            try db.execute(sql: """
                UPDATE deliveries SET notified_cycle = ?
                WHERE note_id = ? AND retry_cycle = ?
                  AND (notified_cycle IS NULL OR notified_cycle != ?)
                """, arguments: [retryCycle, noteID.rawValue.uuidString, retryCycle, retryCycle])
            return db.changesCount == 1
        }
    }
}

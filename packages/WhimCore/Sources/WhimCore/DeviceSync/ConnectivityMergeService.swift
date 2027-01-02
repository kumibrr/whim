import Foundation

public actor ConnectivityMergeService {
    private let store: any WhimStore
    private let files: any AudioFileManaging
    private let root: URL
    private let journal: ConnectivityJournal
    private let device: AttemptDevice
    private let credentials: (any CredentialStore)?
    private let transport: (any PeerTransport)?
    private let clock: any Clock
    private let preferences: (any PreferenceStoring)?
    public nonisolated let managesPreferences: Bool
    private var lastConfigurationContext: String?

    public init(store: any WhimStore, files: any AudioFileManaging, databaseURL: URL,
                root: URL, device: AttemptDevice, credentials: (any CredentialStore)? = nil, transport: (any PeerTransport)? = nil,
                preferences: (any PreferenceStoring)? = nil, clock: any Clock = SystemClock()) throws {
        self.store = store; self.files = files; self.root = root; self.device = device; self.credentials = credentials; self.transport = transport
        self.clock = clock
        self.preferences = preferences; managesPreferences = preferences != nil
        journal = try ConnectivityJournal(databaseURL: databaseURL)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    public func queueWatchRecordingPreferences(_ transfer: WatchRecordingPreferencesTransfer) async throws {
        if try enqueueWatchRecordingPreferences(transfer) { try await flush() }
    }

    func enqueueWatchRecordingPreferences(_ transfer: WatchRecordingPreferencesTransfer,
                                          expectedGeneration: ResetGeneration? = nil) throws -> Bool {
        guard device == .iphone else { return false }
        try transfer.preferences.validate()
        return try journal.enqueueWatchRecordingPreferences(transfer, expectedGeneration: expectedGeneration)
    }

    @discardableResult public func apply(_ envelope: ConnectivityEnvelope) async throws -> NoteID? {
        guard envelope.schemaVersion == 1 else { throw ConnectivityError.unsupportedSchema }
        let needsAppliedAcknowledgement: Bool
        switch envelope.payload { case .reset, .deletion, .watchRecordingPreferences: needsAppliedAcknowledgement = true; default: needsAppliedAcknowledgement = false }
        if !needsAppliedAcknowledgement, try journal.wasApplied(envelope.messageID) {
            try acknowledgeDurable(envelope)
            return nil
        }
        let result = try await applyNew(envelope)
        if envelope.generation == (try generation()) { try journal.markApplied(envelope.messageID) }
        return result
    }

    private func applyNew(_ envelope: ConnectivityEnvelope) async throws -> NoteID? {
        guard envelope.schemaVersion == 1 else { throw ConnectivityError.unsupportedSchema }
        if case .watchRecordingPreferences(let transfer) = envelope.payload {
            try transfer.preferences.validate()
        }
        if case .reset = envelope.payload {
            try await applyReset(envelope)
            try acknowledgeDurable(envelope)
            return nil
        }
        let state = try journal.resetState()
        if !state.complete { try await eraseForReset(state.generation) }
        guard envelope.generation >= state.generation else { return nil }
        try journal.append(envelope)
        if case .deletion = envelope.payload {} else { try acknowledgeDurable(envelope) }
        guard envelope.generation == state.generation else { return nil }
        switch envelope.payload {
        case .watchRecordingPreferences(let transfer):
            guard device == .appleWatch, let preferences else { return nil }
            let saved = try await preferences.load()
            guard transfer.revision >= saved.watchRecordingRevision else { return nil }
            if transfer.revision == saved.watchRecordingRevision {
                guard transfer.preferences == saved.watchRecording else { throw ConnectivityError.invalidConfiguration }
            } else {
                try await preferences.save(saved.replacingWatchRecording(transfer.preferences, revision: transfer.revision))
            }
            try journal.write([transfer.revision], key: "watchRecordingApplied")
            try journal.enqueue(.init(generation: envelope.generation,
                payload: .acknowledgement(.watchRecordingPreferences(transfer.revision))), resubmit: true)
            return nil
        case .acknowledgement(.watchRecordingPreferences(let revision)):
            guard device == .iphone,
                  let outgoing = try journal.read("watchRecordingOutgoing", as: WatchRecordingPreferencesTransfer.self),
                  outgoing.revision == revision else { return nil }
            try journal.write([revision], key: "watchRecordingAcknowledged")
            try journal.acknowledgeApplied(.watchRecordingPreferences(outgoing), generation: envelope.generation)
            return nil
        case .audioRequest(let request):
            guard device == .appleWatch else { return nil }
            try await sendRequestedAudio(request, generation: envelope.generation)
            return nil
        case .audioUnavailable(let request):
            guard device == .iphone else { return nil }
            try await rejectAudio(request.noteID, respondingTo: request.requestID, reason: request.reason ?? "sourceUnavailable")
            return try await mergeState(request.noteID)
        case .acknowledgement(.audio(let id)):
            try journal.acknowledgeAudio(id, generation: envelope.generation)
            return nil
        case .acknowledgement(.durable(let id)):
            try journal.acknowledge(id, durableOnly: true)
            return nil
        case .deletion(let id):
            try await store.delete(noteID: id)
            try journal.discardNotePayloads(id)
            try files.delete(noteID: id)
            try removePendingFile(id)
            try await store.acknowledgeDeletion(noteID: id, endpoint: device)
            try acknowledgeDurable(envelope)
            try journal.enqueue(.init(generation: envelope.generation, payload: .acknowledgement(.deletion(id, device))), resubmit: true)
            return id
        case .acknowledgement(.deletion(let id, let endpoint)):
            if (try await store.deletions()).contains(where: { $0.noteID == id }) {
                try await store.acknowledgeDeletion(noteID: id, endpoint: endpoint)
                if endpoint != device { try journal.acknowledgeApplied(.deletion(id), generation: envelope.generation) }
            }
            return nil
        case .acknowledgement(.configuration(let id)):
            if try await store.latestConfigurationRevision()?.id == id {
                try journal.write([envelope.sentAt], key: "lastSynchronizedAt")
            }
            return nil
        case .acknowledgement(.reset(let endpoint)):
            lastConfigurationContext = nil
            var endpoints = try journal.read("resetAcknowledged", as: [String].self) ?? []
            if !endpoints.contains(endpoint.rawValue) { endpoints.append(endpoint.rawValue) }
            try journal.write(endpoints, key: "resetAcknowledged")
            if endpoint != device { try journal.acknowledgeApplied(.reset, generation: envelope.generation) }
            try journal.write([envelope.sentAt], key: "lastSynchronizedAt")
            return nil
        default: break
        }
        guard let id = envelope.payload.noteID else { return nil }
        for message in try journal.inbox(noteID: id) where message.generation == envelope.generation {
            if case .noteMetadata(let metadata) = message.payload, metadata.id == id {
                _ = try await importNote(metadata)
            }
        }
        return try await mergeState(id)

    }

    struct ReceivedAudioValidation: Sendable {
        let version: ReadableAudioVersion
        let error: LocalAudioError?
    }

    func validateReceivedAudio(at url: URL, metadata envelope: ConnectivityEnvelope) async -> ReceivedAudioValidation? {
        guard envelope.schemaVersion == 1, case .noteMetadata = envelope.payload,
              let current = try? generation(), envelope.generation >= current else { return nil }
        return await Task.detached(priority: .utility) { [files] in
            guard let version = ReadableAudioVersion.read(at: url) else { return nil }
            let error = files.audioError(at: url)
            guard ReadableAudioVersion.read(at: url) == version else { return nil }
            return ReceivedAudioValidation(version: version, error: error)
        }.value
    }

    /// The platform adapter already owns the received file before invoking this actor.
    @discardableResult public func receiveFile(at url: URL, metadata envelope: ConnectivityEnvelope) async throws -> NoteID? {
        try await receiveFile(at: url, metadata: envelope, validation: nil)
    }

    func receiveFile(at url: URL, metadata envelope: ConnectivityEnvelope,
                     validation: ReceivedAudioValidation?) async throws -> NoteID? {
        guard envelope.schemaVersion == 1 else { throw ConnectivityError.unsupportedSchema }
        guard envelope.generation >= (try journal.resetState().generation) else { return nil }
        guard case .noteMetadata(let metadata) = envelope.payload,
              FileManager.default.fileExists(atPath: url.path) else { throw ConnectivityError.invalidFile }
        guard !(try await store.deletions()).contains(where: { $0.noteID == metadata.id }) else { return nil }
        let audioError: LocalAudioError?
        if let validation, ReadableAudioVersion.read(at: url) == validation.version {
            audioError = validation.error
        } else {
            audioError = files.audioError(at: url)
        }
        if audioError != nil {
            guard envelope.generation == (try generation()), device == .iphone, metadata.source == .appleWatch else { return nil }
            _ = try await store.savePendingPeerNote(metadata.finalized(audioURL: files.audioURL(for: metadata.id)))
            try await rejectAudio(metadata.id, respondingTo: metadata.audioRequestID)
            return try await mergeState(metadata.id)
        }
        do {
            let destination = pendingFile(metadata.id, generation: envelope.generation)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            // A resend after an interrupted copy must replace the truncated file, not keep it.
            if files.audioError(at: destination) != nil {
                try copyReplacing(destination, from: url, staging: destination.appendingPathExtension("partial"))
            }
            let durability = SystemFileDurability()
            let sidecar = destination.appendingPathExtension("plist")
            try envelope.encoded().write(to: sidecar, options: .atomic)
            try durability.protect(sidecar, as: .unsent)
            try durability.synchronizeFile(at: sidecar)
            try durability.protect(destination, as: .unsent)
            try durability.synchronizeFile(at: destination)
            try durability.synchronizeDirectory(at: destination.deletingLastPathComponent())
            try durability.synchronizeDirectory(at: root)
            try acknowledgeDurable(envelope)
        } catch {
            if envelope.generation == (try? generation()) { await recordSaveFailure(error, metadata: metadata) }
            throw error
        }
        guard envelope.generation == (try generation()) else { return nil }
        try journal.enqueue(.init(generation: envelope.generation, payload: .acknowledgement(.audio(metadata.id))))
        if let existing = try await store.note(id: metadata.id) {
            _ = try await importNote(.init(existing))
            return try await mergeState(metadata.id)
        }
        for message in try journal.inbox(noteID: metadata.id) where message.generation == envelope.generation {
            if case .noteMetadata(let value) = message.payload, value.id == metadata.id {
                _ = try await importNote(value)
                return try await mergeState(value.id)
            }
        }
        return nil
    }

    private func importNote(_ metadata: NoteTransfer) async throws -> NoteID? {
        guard !(try await store.deletions()).contains(where: { $0.noteID == metadata.id }) else {
            try removePendingFile(metadata.id); return nil
        }
        let existing = try await store.note(id: metadata.id)
        if let existing, existing.audioSynchronization == nil {
            try journal.reconcileAudioRequest(metadata.id, generation: generation())
            try removePendingFile(metadata.id)
            return metadata.id
        }
        let pending = pendingFile(metadata.id)
        if device == .iphone, metadata.source == .appleWatch, existing == nil {
            _ = try await store.savePendingPeerNote(metadata.finalized(audioURL: files.audioURL(for: metadata.id)))
        }
        if try await store.note(id: metadata.id)?.audioSynchronization != nil {
            try journal.reconcileAudioRequest(metadata.id, generation: generation())
        }
        guard FileManager.default.fileExists(atPath: pending.path) else { return existing?.id ?? (device == .iphone && metadata.source == .appleWatch ? metadata.id : nil) }
        // Throwing here would fail every later recovery pass and block all peer sync.
        // Keep the file instead: a resend replaces it, and a transient read error retries on the next pass.
        guard files.audioError(at: pending) == nil else {
            try await requestAudioRepair(metadata.id)
            return metadata.id
        }
        let destination = files.audioURL(for: metadata.id)
        do {
            if files.audioError(at: destination) != nil {
                try copyReplacing(destination, from: pending, staging: pending.appendingPathExtension("partial"))
            }
            guard try files.durableAudio(noteID: metadata.id) != nil else { throw ConnectivityError.invalidFile }
        } catch {
            // The pending file belongs to the received request, which can be older than
            // the Note's current retry. Preserve that identity across recovery, too.
            var receivedMetadata = metadata
            if let data = try? Data(contentsOf: pending.appendingPathExtension("plist")),
               let envelope = try? ConnectivityEnvelope.decode(data),
               envelope.generation == (try? generation()),
               case .noteMetadata(let received) = envelope.payload, received.id == metadata.id {
                receivedMetadata = received
            }
            await recordSaveFailure(error, metadata: receivedMetadata)
            throw error
        }
        if try await store.note(id: metadata.id)?.audioSynchronization != nil {
            try await store.setAudioSynchronization(nil, noteID: metadata.id)
            try journal.reconcileAudioRequest(metadata.id, generation: generation())
        } else {
            _ = try await store.saveFinalized(metadata.finalized(audioURL: destination))
        }
        try removePendingFile(metadata.id)
        return metadata.id
    }

    private func requestAudioRepair(_ id: NoteID) async throws {
        try await rejectAudio(id, respondingTo: nil)
    }

    private func rejectAudio(_ id: NoteID, respondingTo requestID: UUID?, reason: String = "unreadableReceivedAudio") async throws {
        guard var synchronization = try await store.note(id: id)?.audioSynchronization,
              synchronization.status != .failed else { return }
        let previous = synchronization
        // Only the current logical resend can fail. Replays and stale replies are harmless.
        if let requestID {
            guard synchronization.requestID == requestID else { return }
        } else {
            guard synchronization.status == .waiting else { return }
        }
        synchronization.lastFailure = .init(reason: reason, observedAt: clock.now, requestID: requestID)
        if synchronization.transferCount == AudioSynchronization.maximumTransfers {
            synchronization.status = .failed
            synchronization.requestID = nil
        } else {
            synchronization.status = .retrying
            synchronization.transferCount += 1
            synchronization.requestID = UUID()
        }
        guard try await store.replaceAudioSynchronization(previous, with: synchronization, noteID: id) else { return }
        try journal.reconcileAudioRequest(id, generation: generation())
    }

    private func sendRequestedAudio(_ request: AudioTransferRequest, generation: ResetGeneration) async throws {
        if try await store.deletions().contains(where: { $0.noteID == request.noteID }) {
            try await queueDeletion(request.noteID)
            return
        }
        let source = try await store.note(id: request.noteID)
        if let source, source.source == .appleWatch, source.audioExpiredAt == nil {
            try journal.beginAudioHandoff(request.noteID, generation: generation)
        }
        if let reason = sourceUnavailability(source) {
            try journal.enqueue(.init(generation: generation,
                payload: .audioUnavailable(.init(noteID: request.noteID, requestID: request.requestID, reason: reason))))
            return
        }
        guard let source else { return }
        let metadata = ConnectivityEnvelope(messageID: request.requestID, generation: generation,
            payload: .noteMetadata(.init(source, audioRequestID: request.requestID)))
        try journal.enqueue(metadata, file: source.audioURL)
    }

    private func sourceUnavailability(_ note: Note?) -> String? {
        guard let note else { return "missingNote" }
        if note.audioExpiredAt != nil { return "expiredAudio" }
        if note.source != .appleWatch || note.audioSynchronization != nil { return "sourceNotReady" }
        switch files.audioError(at: note.audioURL) {
        case .missing: return "missingAudio"
        case .some: return "unreadableAudio"
        case nil: return nil
        }
    }

    /// Diagnostic persistence is best effort and must never replace the original save error.
    private func recordSaveFailure(_ error: Error, metadata: NoteTransfer) async {
        do {
            guard device == .iphone, metadata.source == .appleWatch,
                  !(try await store.deletions()).contains(where: { $0.noteID == metadata.id }) else { return }
            let note = try await store.savePendingPeerNote(metadata.finalized(audioURL: files.audioURL(for: metadata.id)))
            guard var state = note.audioSynchronization else { return }
            if let requestID = metadata.audioRequestID {
                guard state.requestID == requestID else { return }
            } else { guard state.status == .waiting else { return } }
            let previous = state
            state.lastFailure = .init(reason: "localSaveFailed", observedAt: clock.now,
                requestID: state.requestID, systemError: .init(error: error, observedAt: clock.now))
            _ = try await store.replaceAudioSynchronization(previous, with: state, noteID: metadata.id)
        } catch { /* Retain the primary exception and all recoverable files. */ }
    }

    private func mergeState(_ id: NoteID) async throws -> NoteID? {
        guard let note = try await store.note(id: id) else { return nil }
        let current = try generation()
        let messages = try journal.inbox(noteID: id).filter { $0.generation == current }
        for message in messages {
            switch message.payload {
            case .attempt(let attempt):
                // The peer only attempts a recovered Note after the user sent it there; review
                // is not synchronized, so follow that decision here. A still-ineligible Note
                // (e.g. audio unreadable on this device) skips the peer's record: rejecting it
                // would fail every later recovery pass and block all peer sync.
                do {
                    if note.requiresReview { try await store.send(noteID: id) }
                    _ = try await store.apply(attempt.event, to: id)
                } catch WhimStoreError.notEligible { continue }
            case .receipt(let receipt): _ = try await store.apply(.receipt(receipt), to: id)
            case .audioUnavailable(let response) where device == .iphone:
                try await rejectAudio(id, respondingTo: response.requestID, reason: response.reason ?? "sourceUnavailable")
            default: break
            }
        }
        // iPhone is the sole enrichment writer. A deterministic lexical tie-break also
        // converges duplicate transcription completions without trusting device clocks.
        let titles = messages.compactMap { message -> TitleTransfer? in
            if case .title(let title) = message.payload, title.source == .transcription { return title }
            return nil
        }.sorted { $0.title < $1.title }
        if let title = titles.last { try await store.updateTitle(noteID: id, title: title.title, source: title.source) }
        return id
    }

    /// Credentials arrive only through the authenticated system peer context, and go
    /// directly to Keychain. They never enter the protocol journal.
    public func receiveConfiguration(_ envelope: ConnectivityEnvelope, credentials secrets: StoredWebhookCredentials) async throws {
        guard envelope.schemaVersion == 1 else { throw ConnectivityError.unsupportedSchema }
        guard case .configuration(let revision) = envelope.payload, device == .appleWatch,
              envelope.generation == (try generation()), try journal.resetState().complete,
              let credentials else { return }
        let validation = WebhookValidator.validate(.init(endpoint: secrets.endpoint.absoluteString,
            bearerToken: secrets.bearerToken, hmacSecret: secrets.hmacSecret, customHeaders: secrets.customHeaders))
        guard validation.value != nil else { throw ConnectivityError.invalidConfiguration }
        if let latest = try await store.latestConfigurationRevision(),
           (latest.changedAt, latest.id.rawValue.uuidString) > (revision.changedAt, revision.id.rawValue.uuidString) { return }
        try await credentials.save(secrets, for: revision.id)
        try await store.saveConfigurationRevision(revision)
        try journal.write([envelope.sentAt], key: "lastSynchronizedAt")
        try journal.enqueue(.init(generation: envelope.generation, payload: .acknowledgement(.configuration(revision.id))))
    }

    /// Finish destructive work before admitting any new Recording Session.
    @discardableResult public func recoverReset() async throws -> Bool {
        let before = try journal.resetState()
        let resets = try journal.inboxResets()
        if let latest = resets.max(by: { $0.generation < $1.generation }) { _ = try await apply(latest) }
        let state = try journal.resetState()
        if !state.complete { try await eraseForReset(state.generation) }
        return !before.complete || before.generation != state.generation
    }

    public func recover() async throws {
        try await recoverReset()
        try await recoverPreparedState()
    }

    public func recoverPreparedState() async throws {
        let state = try journal.resetState()
        for envelope in try journal.inbox() where envelope.generation == state.generation {
            if case .reset = envelope.payload { continue }
            _ = try await applyNew(envelope)
        }
        // Rejected file metadata never enters the ordinary inbox: replaying it as
        // a control message would falsely acknowledge the rejected file as durable.
        // Its metadata-only Note is enough to reconstruct interrupted repair intent.
        for id in try await store.audioSynchronizationNoteIDs() {
            try Task.checkCancellation()
            if let note = try await store.note(id: id), note.audioSynchronization != nil {
                _ = try await importNote(.init(note))
            }
        }
        for deletion in try await store.deletions() {
            try files.delete(noteID: deletion.noteID)
            if Set(deletion.acknowledgedEndpoints).count < 2 { try await queueDeletion(deletion.noteID) }
        }
    }

    public func queueNote(_ id: NoteID) async throws {
        if try await enqueueNote(id) { try await flush() }
    }

    func enqueueNote(_ id: NoteID) async throws -> Bool {
        guard try journal.resetState().complete else { return false }
        guard let (note, attempts) = try await store.noteWithDeliveryAttempts(id: id),
              note.audioSynchronization == nil else { return false }
        let current = try generation()
        if device == .appleWatch, note.source == .appleWatch, note.audioExpiredAt == nil {
            try journal.beginAudioHandoff(id, generation: current)
        }
        let metadata = ConnectivityEnvelope(generation: current, payload: .noteMetadata(.init(note)))
        var outgoing = [ConnectivityJournal.Outgoing(envelope: metadata)]
        if device == .appleWatch, note.source == .appleWatch {
            if files.audioError(at: note.audioURL) == nil {
                outgoing.append(.init(envelope: .init(generation: current, payload: metadata.payload), file: note.audioURL))
            } else {
                let payload = ConnectivityEnvelope.Payload.audioUnavailable(.init(noteID: id, reason: sourceUnavailability(note)))
                outgoing.append(.init(envelope: .init(generation: current, payload: payload)))
            }
        }
        for attempt in attempts {
            let transfer: AttemptTransfer
            if let failure = note.delivery.failedAttempts.first(where: { $0.attempt.id == attempt.id }) {
                // Error excerpts remain local, even if the HTTP adapter sanitized them.
                transfer = .failed(.init(attempt: failure.attempt, failedAt: failure.failedAt,
                    reason: failure.reason, retryAfter: failure.retryAfter))
            } else { transfer = .started(attempt) }
            outgoing.append(.init(envelope: .init(generation: current, payload: .attempt(transfer))))
        }
        if let receipt = note.delivery.receipt {
            outgoing.append(.init(envelope: .init(generation: current, payload: .receipt(receipt))))
        }
        if device == .iphone, note.titleSource == .transcription {
            let title = TitleTransfer(noteID: id, title: note.title, source: .transcription)
            outgoing.append(.init(envelope: .init(generation: current, payload: .title(title))))
        }
        try journal.enqueue(outgoing)
        return true
    }

    /// Keep the source file until the companion confirms its durable handoff.
    public func pendingAudioNoteIDs() throws -> Set<NoteID> { try journal.pendingAudioNoteIDs() }

    public func retryAudio(_ id: NoteID) async throws {
        guard let previous = try await store.note(id: id)?.audioSynchronization else { return }
        if try await enqueueAudioRetry(id, replacing: previous) { try await flush() }
    }

    func enqueueAudioRetry(_ id: NoteID, replacing previous: AudioSynchronization) async throws -> Bool {
        var synchronization = AudioSynchronization(status: .retrying, transferCount: 1)
        synchronization.requestID = UUID()
        guard try await store.replaceAudioSynchronization(previous, with: synchronization, noteID: id) else { return false }
        try journal.reconcileAudioRequest(id, generation: generation())
        return true
    }

    public func queueDeletion(_ id: NoteID) async throws {
        try await enqueueDeletion(id)
        try await flush()
    }

    func enqueueDeletion(_ id: NoteID) async throws {
        try journal.enqueue(.init(generation: generation(), payload: .deletion(id)))
        try journal.discardNotePayloads(id)
        try removePendingFile(id)
        try await store.acknowledgeDeletion(noteID: id, endpoint: device)
    }

    public func flush() async throws {
        // Activation alone does not mean a companion is installed. Keep the
        // journal pending until it is available; reachability is not required.
        guard let transport, transport.isActivated, transport.isAvailable else { return }
        let current = try generation()
        try submit(journal.outgoing(), generation: current, through: transport)
        guard device == .iphone, let credentials, let revision = try await store.latestConfigurationRevision() else { return }
        let identity = String(current.counter) + current.origin.uuidString + revision.id.rawValue.uuidString
        guard lastConfigurationContext != identity, let secret = try await credentials.credentials(for: revision.id) else { return }
        let previouslyPublished = lastConfigurationContext
        guard try await store.latestConfigurationRevision()?.id == revision.id,
              try generation() == current, lastConfigurationContext == previouslyPublished,
              lastConfigurationContext != identity, transport.isActivated, transport.isAvailable else { return }
        try transport.updateContext(.init(generation: current, payload: .configuration(revision)), credentials: secret)
        lastConfigurationContext = identity
    }

    private func submit(_ outgoing: [ConnectivityJournal.Outgoing], generation: ResetGeneration,
                        through transport: any PeerTransport) throws {
        guard !outgoing.isEmpty else { return }
        var submitted: [UUID] = [], acknowledged: [UUID] = []
        let result = Result {
            try transport.withTransferBatch {
                for pending in outgoing {
                    guard pending.envelope.generation == generation else {
                        submitted.append(pending.envelope.messageID); continue
                    }
                    if let file = pending.file {
                        if FileManager.default.fileExists(atPath: file.path) { try transport.transferFile(at: file, metadata: pending.envelope) }
                    } else { try transport.transfer(pending.envelope) }
                    if case .acknowledgement = pending.envelope.payload { acknowledged.append(pending.envelope.messageID) }
                    else { submitted.append(pending.envelope.messageID) }
                }
            }
        }
        // Keep what the system accepted even if a later message failed.
        try journal.settle(submitted: submitted, acknowledged: acknowledged)
        try result.get()
    }

    public func activated() async throws {
        try journal.replayUnacknowledged()
        lastConfigurationContext = nil
        try await flush()
    }

    private func acknowledgeDurable(_ envelope: ConnectivityEnvelope) throws {
        if case .acknowledgement = envelope.payload { return }
        if case .configuration = envelope.payload { return }
        try journal.enqueue(.init(generation: envelope.generation, payload: .acknowledgement(.durable(envelope.messageID))), resubmit: true)
    }

    public func completeReceivedFile(_ url: URL) throws { try transport?.completeReceivedFile(url) }

    public func retryTransfer(_ id: UUID) async throws {
        try requeueFailedTransfer(id)
        try await flush()
    }

    func requeueFailedTransfer(_ id: UUID) throws {
        try journal.submitted(id, value: false)
    }

    public func status(recordingPreferencesRevision: UInt64? = nil) throws -> WatchSettingsProjection {
        let reset = try journal.resetState()
        let endpoints = try journal.read("resetAcknowledged", as: [String].self) ?? []
        let outgoing = try journal.read("watchRecordingOutgoing", as: WatchRecordingPreferencesTransfer.self)
        let expected = recordingPreferencesRevision ?? outgoing?.revision
        let appliedKey = device == .iphone ? "watchRecordingAcknowledged" : "watchRecordingApplied"
        let applied = try journal.read(appliedKey, as: [UInt64].self)?.first
        let preferenceState = expected.map { $0 == applied ? "synchronized" : "pending" } ?? "unavailable"
        let available = transport?.isAvailable == true
        return WatchSettingsProjection(availability: available ? "available" : "unavailable",
            lastSynchronizedAt: try journal.read("lastSynchronizedAt", as: [Date].self)?.first,
            resetState: reset.generation == .initial ? "idle" : endpoints.count >= 2 ? "synchronized" : "pending",
            recordingPreferencesState: preferenceState,
            availabilityReason: available ? nil : transport?.unavailabilityReason?.rawValue,
            connectionDetails: transport?.connectionDetails)
    }

    public func generation() throws -> ResetGeneration { try journal.resetState().generation }

    public func prepareReset(now: Date = Date()) throws -> ConnectivityEnvelope {
        let current = try generation()
        let ticks = UInt64(max(0, now.timeIntervalSince1970 * 1_000))
        let next = ResetGeneration(counter: max(current.counter, ticks) + 1, origin: UUID())
        let envelope = ConnectivityEnvelope(generation: next, payload: .reset)
        try journal.enqueue(envelope, reset: .init(generation: next, complete: false))
        return envelope
    }

    private func applyReset(_ envelope: ConnectivityEnvelope) async throws {
        let state = try journal.resetState()
        guard envelope.generation >= state.generation else { return }
        if envelope.generation == state.generation && state.complete {
            try journal.enqueue(.init(generation: state.generation, payload: .acknowledgement(.reset(device))), resubmit: true)
            return
        }
        try journal.write(ConnectivityJournal.ResetState(generation: envelope.generation, complete: false), key: "reset")
        try await eraseForReset(envelope.generation)
        for pending in try journal.inbox() where pending.generation == envelope.generation {
            _ = try await applyNew(pending)
        }
    }

    private func eraseForReset(_ generation: ResetGeneration) async throws {
        // Barrier is already durable. Repeating erasure after a crash is safe until complete.
        for id in try files.durableNoteIDs() { try files.delete(noteID: id) }
        for session in try await store.recordingSessions() { try files.deleteTemporary(sessionID: session.id) }
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            let parts = file.lastPathComponent.split(separator: "_", maxSplits: 1)
            if parts.count == 2, let counter = UInt64(parts[0]), let origin = UUID(uuidString: String(parts[1])),
               ResetGeneration(counter: counter, origin: origin) < generation { try FileManager.default.removeItem(at: file) }
        }
        try await store.reset()
        try await credentials?.removeAll()
        try await preferences?.reset()
        try journal.clearWatchRecordingState()
        try journal.discard(before: generation)
        try journal.write([Date](), key: "lastSynchronizedAt")
        try journal.write([device.rawValue], key: "resetAcknowledged")
        try journal.write(ConnectivityJournal.ResetState(generation: generation, complete: true), key: "reset")
        try journal.enqueue(.init(generation: generation, payload: .acknowledgement(.reset(device))), resubmit: true)
    }

    private func removePendingFile(_ id: NoteID) throws {
        let audio = pendingFile(id)
        for file in [audio, audio.appendingPathExtension("plist"), audio.appendingPathExtension("partial")]
        where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
        if FileManager.default.fileExists(atPath: audio.deletingLastPathComponent().path) {
            try SystemFileDurability().synchronizeDirectory(at: audio.deletingLastPathComponent())
        }
    }

    /// Copy to a staging file and move it into place, so an interrupted copy never
    /// leaves a truncated file under the final name. Staging stays in the peer folder,
    /// which pending-file removal and reset already clean up.
    private func copyReplacing(_ destination: URL, from source: URL, staging: URL) throws {
        if FileManager.default.fileExists(atPath: staging.path) { try FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: source, to: staging)
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.moveItem(at: staging, to: destination)
    }

    private func pendingFile(_ id: NoteID, generation: ResetGeneration? = nil) -> URL {
        let current = generation ?? (try? self.generation()) ?? .initial
        return root.appendingPathComponent(String(current.counter) + "_" + current.origin.uuidString)
            .appendingPathComponent(id.rawValue.uuidString + ".m4a")
    }
}

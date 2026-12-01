import Foundation
import GRDB
import Synchronization
import XCTest
@testable import WhimCore

final class WhimServiceIntegrationTests: XCTestCase {
    func testStatusChangePublishesSettingsWithoutStartingRecovery() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        let entered = expectation(description: "Status refresh must not start recovery")
        entered.isInverted = true
        let files = SuspendedRecoveryFiles(base: h.files, entered: entered, blockInventory: true)
        defer { files.release() }
        let client = h.makeService(recoveryFiles: files)
        let events = client.events()
        let finished = expectation(description: "Status event returns without recovery")
        let task = Task { try await client.receivePeer(.statusChanged); finished.fulfill() }
        await fulfillment(of: [finished], timeout: 1)
        await fulfillment(of: [entered], timeout: 0.1)
        files.release()
        try await task.value
        let received = await collectEvents(events, until: .settingsChanged)
        XCTAssertEqual(received.map(\.type), [.settingsChanged])
    }

    // Break: diagnostics disappear at either owned forwarding layer before Settings.
    func testSettingsCarrySafeLiveConnectionFactsThroughTheRealAdapter() async throws {
        let h = try WhimFacadeHarness()
        defer { h.remove() }
        let session = SettingsConnectivitySession()
        let failure = SynchronizationSystemError(error: NSError(domain: "WCErrorDomain", code: 7004,
            userInfo: [NSLocalizedDescriptionKey: "/private/audio.m4a token=secret"]),
            observedAt: Date(timeIntervalSince1970: 1_790_000_000))
        let facts = PeerConnectionDetails(supported: true, activationState: "notActivated", paired: true,
            counterpartAppInstalled: true, reachable: false, pendingStateTransfers: 2, pendingAudioTransfers: 1,
            activationFailure: failure)
        session.set(available: false, activated: false, reason: .inactive, details: facts)
        let peer = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone,
            transport: WatchConnectivityAdapter(session: session))
        let client: any WhimClient = h.makeService(peer: peer)
        let settings = try await client.settings()
        XCTAssertEqual(settings.watch.connectionDetails, facts)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(settings), as: UTF8.self).contains("secret"))

        session.set(available: true, activated: true, reason: nil,
            details: .init(supported: true, activationState: "activated", paired: true,
                counterpartAppInstalled: true, reachable: false, lastTransferFailure: failure))
        let available = try await client.settings().watch
        XCTAssertEqual(available.availability, "available")
        XCTAssertNil(available.availabilityReason)
        XCTAssertEqual(available.connectionDetails?.reachable, false)
        XCTAssertNil(available.connectionDetails?.activationFailure)
        XCTAssertEqual(available.connectionDetails?.lastTransferFailure, failure)
    }

    // Break: the adapter, merge service, or facade drops the system's reason before Settings.
    func testSettingsExplainSystemWatchUnavailabilityAndClearTheReasonWhenAvailable() async throws {
        let h = try WhimFacadeHarness()
        defer { h.remove() }
        let session = SettingsConnectivitySession()
        let peer = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone,
            transport: WatchConnectivityAdapter(session: session))
        let client: any WhimClient = h.makeService(peer: peer)

        // These are literal system-boundary responses, not a fake implementation of reason selection.
        for (activated, reason, expected) in [
            (false, PeerUnavailabilityReason.inactive, "inactive"),
            (false, .unsupported, "unsupported"),
            (true, .unpaired, "unpaired"),
            (true, .appNotInstalled, "appNotInstalled")
        ] {
            session.set(available: false, activated: activated, reason: reason)
            let unavailable = try await client.settings().watch
            XCTAssertEqual(unavailable.availability, "unavailable")
            XCTAssertEqual(unavailable.availabilityReason, expected)

            // An installed, activated, paired Watch stays available while unreachable.
            // Even a stale boundary reason must disappear from the available projection.
            session.set(available: true, activated: true, reason: reason)
            let available = try await client.settings().watch
            XCTAssertEqual(available.availability, "available")
            XCTAssertNil(available.availabilityReason)
        }
        session.set(available: false, activated: true, reason: nil)
        let unknown = try await client.settings().watch
        XCTAssertEqual(unknown.availability, "unavailable")
        XCTAssertNil(unknown.availabilityReason, "A system with no known reason must remain unexplained")
    }

    // Break: iPhone trusts draft revision metadata or never publishes a saved offline choice.
    func testPhoneWatchPreferencesAllocateRevisionAndPublishAfterReconnectionWithoutWebhook() async throws {
        let h = try WhimFacadeHarness()
        defer { h.remove() }
        let transport = RetentionPeerTransport()
        let peer = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, transport: transport, preferences: h.preferences)
        let client = h.makeService(peer: peer)
        try await client.updatePreferences(.init(retentionPolicy: .never, transcriptionEnabled: false,
            transcriptionLocaleIdentifier: "es-ES",
            watchRecording: .init(autoStopEnabled: false, silenceDurationSeconds: 10), watchRecordingRevision: 999))
        let saved = try await client.settings().preferences
        XCTAssertEqual(saved.watchRecordingRevision, 1, "Only the service allocates revisions")
        transport.connect()
        try await client.receivePeer(.activated)
        let values = transport.states.compactMap { envelope -> WatchRecordingPreferencesTransfer? in
            if case .watchRecordingPreferences(let value) = envelope.payload { return value }
            return nil
        }
        XCTAssertEqual(values.last?.revision, 1)
        XCTAssertEqual(values.last?.preferences, saved.watchRecording)
        let settings = try await client.settings()
        XCTAssertEqual(settings.watch.recordingPreferencesState, "pending")
        XCTAssertNil(settings.webhook)
        try await client.updatePreferences(.init(retentionPolicy: .oneDay, transcriptionEnabled: false,
            transcriptionLocaleIdentifier: "es-ES", watchRecording: saved.watchRecording))
        let unchanged = try await client.settings().preferences
        XCTAssertEqual(unchanged.watchRecordingRevision, 1)
    }

    func testFailedWatchTransferResubmitsWithoutBlockingCapture() async throws {
        let harness = try WhimFacadeHarness(); defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let credentials = FacadeCredentials()
        let transport = RetentionPeerTransport()
        let peer = try ConnectivityMergeService(store: harness.store, files: harness.files, databaseURL: harness.databaseURL,
            root: harness.root.appendingPathComponent("Peer"), device: .iphone, credentials: credentials, transport: transport)
        let client = harness.makeService(peer: peer)
        try await client.launch()
        transport.connect()
        try await peer.queueWatchRecordingPreferences(.init(revision: 1, preferences: .default))
        let sent = try XCTUnwrap(transport.states.first)

        let blocked = expectation(description: "Resubmission is waiting on the Watch configuration lookup")
        await credentials.suspendReads(entered: blocked)
        let retry = Task { try await client.receivePeer(.transferFailed(sent.messageID)) }
        await fulfillment(of: [blocked], timeout: 2)

        let started = expectation(description: "Record starts while the retry is still suspended")
        let record = Task {
            _ = try await client.startRecording(source: .iphone)
            started.fulfill()
        }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(transport.states.map(\.messageID), [sent.messageID, sent.messageID])
        await credentials.resumeReads()
        try await retry.value
        try await record.value
        try await client.discardRecording()
    }

    func testWatchReconnectReplaysPreferencesOnceWithoutBlockingCapture() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        _ = try await h.configuration.save(.init(endpoint: "https://example.com/whim"))
        let credentials = FacadeCredentials()
        let transport = RetentionPeerTransport()
        let peer = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: credentials,
            transport: transport, preferences: h.preferences)
        let client = h.makeService(peer: peer)
        try await client.launch()

        let blocked = expectation(description: "Reconnect waits on the Watch configuration lookup")
        await credentials.suspendReads(entered: blocked)
        transport.connect()
        let reconnect = Task { try await client.receivePeer(.activated) }
        await fulfillment(of: [blocked], timeout: 2)

        let started = expectation(description: "Record starts before reconnect finishes")
        let record = Task {
            _ = try await client.startRecording(source: .iphone)
            started.fulfill()
        }
        await fulfillment(of: [started], timeout: 2)
        await credentials.resumeReads()
        try await reconnect.value
        try await record.value
        let transfers = transport.states.compactMap { envelope -> WatchRecordingPreferencesTransfer? in
            if case .watchRecordingPreferences(let transfer) = envelope.payload { return transfer }
            return nil
        }
        let saved = await h.preferences.load()
        XCTAssertEqual(transfers, [.init(revision: saved.watchRecordingRevision, preferences: saved.watchRecording)])
        try await client.discardRecording()
    }

    func testPreferenceSaveFinishesWhileStartupRecoveryInventoryWaits() async throws {
        let harness = try WhimFacadeHarness(); defer { harness.remove() }
        let entered = expectation(description: "Startup recovery is still reading its audio inventory")
        let files = SuspendedRecoveryFiles(base: harness.files, entered: entered, blockInventory: true)
        let client = harness.makeService(recoveryFiles: files)
        let recovery = Task { try await client.launch() }
        await fulfillment(of: [entered], timeout: 2)

        let finished = expectation(description: "Settings Save finishes while recovery waits")
        let save = Task {
            try await client.updatePreferences(.init(retentionPolicy: .sevenDays, transcriptionEnabled: false,
                transcriptionLocaleIdentifier: nil))
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 2)
        let saved = await harness.preferences.load()
        XCTAssertEqual(saved.retentionPolicy, .sevenDays)
        files.release()
        try await save.value
        try await recovery.value
    }

    func testSavingWatchPreferencesFinishesAndAllowsCaptureBeforeSyncCompletes() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        _ = try await h.configuration.save(.init(endpoint: "https://example.com/whim"))
        let credentials = FacadeCredentials()
        let transport = RetentionPeerTransport()
        let peer = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: credentials,
            transport: transport, preferences: h.preferences)
        let client = h.makeService(peer: peer)
        try await client.launch()

        let saved = expectation(description: "The locally saved settings are published")
        let events = client.events()
        let observer = Task {
            for await event in events where event.type == .settingsChanged {
                saved.fulfill()
                break
            }
        }
        defer { observer.cancel() }
        let blocked = expectation(description: "Watch delivery is suspended at its configuration lookup")
        await credentials.suspendReads(entered: blocked)
        transport.connect()
        let choice = WatchRecordingPreferences(autoStopEnabled: false, silenceDurationSeconds: 10)
        let finished = expectation(description: "Save finishes while Watch sync is still suspended")
        let update = Task {
            try await client.updatePreferences(.init(retentionPolicy: .never, transcriptionEnabled: false,
                transcriptionLocaleIdentifier: nil, watchRecording: choice))
            finished.fulfill()
        }
        await fulfillment(of: [blocked], timeout: 2)

        let started = expectation(description: "Record starts while Watch sync is still suspended")
        let record = Task {
            _ = try await client.startRecording(source: .iphone)
            started.fulfill()
        }
        await fulfillment(of: [saved, finished, started], timeout: 2)
        let current = await h.preferences.load()
        XCTAssertEqual(current.watchRecording, choice)
        XCTAssertEqual(current.watchRecordingRevision, 1)
        await credentials.resumeReads()
        try await update.value
        try await record.value
        try await client.discardRecording()
    }

    // Break: facade reset recovery erases settings the peer has just replayed in the new generation.
    func testResetRecoveryKeepsReplayedWatchPreferencesBeforeCapture() async throws {
        let h = try WhimFacadeHarness()
        defer { h.remove() }
        let peer = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .appleWatch, preferences: h.preferences)
        let reset = try await peer.prepareReset()
        let inbox = try ConnectivityInbox(databaseURL: h.databaseURL)
        try inbox.capture(reset.encoded())
        try inbox.capture(ConnectivityEnvelope(generation: reset.generation, payload: .watchRecordingPreferences(.init(
            revision: 1, preferences: .init(autoStopEnabled: true, silenceDurationSeconds: 2)))).encoded())
        let client = h.makeService(peer: peer)
        _ = try await client.startup()
        let settings = try await client.settings()
        XCTAssertEqual(settings.preferences.watchRecording.silenceDurationSeconds, 2)
        XCTAssertEqual(settings.preferences.watchRecordingRevision, 1)
    }

    // Break: facade entry points omit the Watch preference snapshot or bypass its Workflow.
    func testWatchSilenceUsesNormalSaveAndDeliveryWithDefaultPreferences() async throws {
        for status in [DeliveryStatus.sent, .queued, .setupRequired] {
            let h = try WhimFacadeHarness()
            defer { h.remove() }
            if status != .setupRequired { _ = try await h.configuration.save(.init(endpoint: "https://example.com/whim")) }
            let client = h.makeService(isConnected: { status != .queued })
            let session = try await client.startRecording(source: .appleWatch)
            for tick in 0...2 { await h.recorder.emit(.meter(elapsed: Double(tick) / 10, peakPowerDBFS: -20)) }
            for tick in 3...33 { await h.recorder.emit(.meter(elapsed: Double(tick) / 10, peakPowerDBFS: -60)) }
            let detail = try await waitForNote(client: client, status: status)
            XCTAssertEqual(detail?.id, session.noteID)
            let notes = try await client.listNotes(filter: .all)
            XCTAssertEqual(notes.count, 1)
            let active = try await client.activeRecording()
            XCTAssertNil(active)
            try await client.discardRecording()
        }
    }

    // Break: invalid Watch settings partially overwrite other saved preferences.
    func testInvalidWatchDurationDoesNotSaveAnyPreferences() async throws {
        let h = try WhimFacadeHarness()
        defer { h.remove() }
        let client = h.makeService()
        do {
            try await client.updatePreferences(.init(retentionPolicy: .never, transcriptionEnabled: false,
                transcriptionLocaleIdentifier: "es-ES",
                watchRecording: .init(autoStopEnabled: false, silenceDurationSeconds: 11)))
            XCTFail("Invalid silence duration was accepted")
        } catch WatchRecordingPreferences.ValidationError.invalidSilenceDuration { }
        let saved = try await client.settings().preferences
        XCTAssertEqual(saved, .default)
    }

    func testConfigurationAndDeletionRefreshBackgroundEligibility() async throws {
        let harness = try WhimFacadeHarness(responses: [HTTPResponse(statusCode: 500)])
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/old"))
        let background = FacadeBackgroundScheduler()
        let client = harness.makeService(background: background)
        _ = try await client.startRecording(source: .iphone)
        let stopped = try await client.stopRecording()
        let saved = try XCTUnwrap(stopped)
        await harness.scheduler.waitForCount(1)
        try await client.performBackgroundMaintenance()
        let original = await background.request
        XCTAssertEqual(original?.earliest, harness.clock.now.addingTimeInterval(60))
        _ = try await client.updateWebhook(.init(endpoint: "https://example.com/new"))
        let updated = await background.request
        XCTAssertEqual(updated?.earliest, harness.clock.now)
        try await client.delete(noteID: saved.id)
        let deleted = await background.request
        XCTAssertNil(deleted)
    }

    func testBackgroundExpirationReleasesDeliveryLeaseAndPreservesRetryEligibility() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let connected = FacadeConnectivity()
        let background = FacadeBackgroundScheduler()
        let client = harness.makeService(isConnected: { await connected.read() }, background: background)
        _ = try await client.startRecording(source: .iphone)
        let stopped = try await client.stopRecording()
        let note = try XCTUnwrap(stopped)
        await connected.waitUntilRead()
        await harness.transport.suspendResponses()
        await connected.connect()
        let task = Task { try await client.performBackgroundMaintenance() }
        _ = try await waitForNote(client: client, status: .sending)
        task.cancel()
        _ = try? await task.value
        let owner = UUID()
        let acquired = try await harness.store.acquireLease(.delivery, noteID: note.id, owner: owner,
            until: harness.clock.now.addingTimeInterval(135))
        XCTAssertTrue(acquired, "Expiration must join delivery and release its lease")
        if acquired { try await harness.store.releaseLease(.delivery, noteID: note.id, owner: owner) }
        let pending = await background.request
        XCTAssertEqual(pending, BackgroundWork(earliest: harness.clock.now.addingTimeInterval(135), requiresNetwork: true))
        await harness.transport.resumeResponses()
        try await client.reset()
    }

    func testStartupSubmitsArchivedNotesInBatches() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        _ = try await h.configuration.save(.init(endpoint: "https://example.com/whim"))
        var ids: [NoteID] = []
        for offset in 0..<66 {
            let id = NoteID()
            ids.append(id)
            let createdAt = h.clock.now.addingTimeInterval(-Double(offset))
            _ = try await h.store.saveFinalized(.init(id: id, recordingSessionID: .init(), title: "Archived Note",
                titleSource: .timestamp, createdAt: createdAt, duration: 1, source: .iphone,
                captureOutcome: .completed, requiresReview: false, audioURL: h.files.audioURL(for: id)))
            _ = try await h.store.apply(.receipt(.init(attemptID: .init(), noteID: id,
                receivedAt: createdAt, statusCode: 204)), to: id)
            _ = try await h.store.markAudioExpired(noteID: id, at: createdAt)
            try await h.store.markAudioCleanupCompleted(noteID: id)
        }
        let transport = RetentionPeerTransport(); transport.connect()
        let credentials = FacadeCredentials()
        let historyReads = Mutex(0)
        let attemptReads = Mutex(0)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            db.trace { event in
                let sql = event.description
                if sql.contains("FROM notes LEFT JOIN deliveries ON deliveries.note_id = notes.id ORDER BY notes.created_at") {
                    historyReads.withLock { $0 += 1 }
                }
                if sql.contains("FROM attempts WHERE note_id") { attemptReads.withLock { $0 += 1 } }
            }
        }
        let store = try SQLiteWhimStore(database: DatabaseQueue(path: h.databaseURL.path, configuration: configuration),
            now: { h.clock.now })
        let peer = try ConnectivityMergeService(store: store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: credentials, transport: transport)

        try await h.makeService(store: store, peer: peer).launch()

        let metadata = transport.states.compactMap { envelope -> NoteID? in
            if case .noteMetadata(let note) = envelope.payload { return note.id }
            return nil
        }
        let receipts = transport.states.compactMap { envelope -> NoteID? in
            if case .receipt(let receipt) = envelope.payload { return receipt.noteID }
            return nil
        }
        XCTAssertEqual(metadata, ids)
        XCTAssertEqual(receipts, ids)
        XCTAssertEqual(historyReads.withLock { $0 }, 0, "Startup sync needs Note IDs, not a History projection")
        XCTAssertEqual(attemptReads.withLock { $0 }, ids.count, "Each Note's Attempt rows are read once")
        let configurationLookups = await credentials.readCount
        XCTAssertEqual(configurationLookups, 2, "Startup drains the queue in batches of 64 Notes")
    }

    func testCaptureCommandsFinishWhileMaintenanceIsSchedulingBackgroundWork() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let scheduling = expectation(description: "Maintenance reached the background scheduler")
        let background = SuspendedBackgroundScheduler(entered: scheduling)
        let client = harness.makeService(background: background)
        let recording = try await client.startRecording(source: .iphone)
        let maintenance = Task { try await client.maintain() }
        await fulfillment(of: [scheduling], timeout: 2)

        let completed = expectation(description: "Stop saves and Record starts while maintenance is suspended")
        let capture = Task {
            let saved = try await client.stopRecording()
            XCTAssertNotNil(saved)
            let next = try await client.startRecording(source: .iphone)
            XCTAssertNotEqual(next.sessionID, recording.sessionID)
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 2)
        await background.release()
        try await maintenance.value
        try await capture.value
        try await client.discardRecording()
    }

    func testMaintenanceSchedulesOfflineDeliveryAndResetCancelsIt() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let background = FacadeBackgroundScheduler()
        let notifications = FacadeNotificationProbe()
        let client = harness.makeService(isConnected: { false }, background: background, notifications: notifications)
        _ = try await client.startRecording(source: .iphone)
        _ = try await client.stopRecording()
        try await client.maintain()
        let scheduled = await background.request
        XCTAssertEqual(scheduled, BackgroundWork(earliest: harness.clock.now, requiresNetwork: true))
        try await client.reset()
        let cancelled = await background.request
        XCTAssertNil(cancelled)
        let cancellations = await notifications.cancellations
        XCTAssertEqual(cancellations, 1)
    }

    // Break: cached startup maintenance never reevaluates retention on foreground.
    func testForegroundMaintenanceExpiresAudioWhenReceiptDeadlinePasses() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client = harness.makeService()
        try await client.updatePreferences(.init(retentionPolicy: .oneDay,
            transcriptionEnabled: false, transcriptionLocaleIdentifier: nil))
        _ = try await client.startRecording(source: .iphone)
        let stopped = try await client.stopRecording()
        let saved = try XCTUnwrap(stopped)
        _ = try await waitForNote(client: client, status: .sent)
        try await client.maintain()
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.files.audioURL(for: saved.id).path))
        let stream = client.events()
        let expiryPublished = expectation(description: "Expiry updates the visible Note")
        let observation = Task {
            for await event in stream where event.note?.id == saved.id && event.note?.hasLocalAudio == false {
                expiryPublished.fulfill()
                break
            }
        }
        defer { observation.cancel() }
        harness.clock.advance(by: 86_400)
        try await client.maintain()
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.files.audioURL(for: saved.id).path))
        await fulfillment(of: [expiryPublished], timeout: 1)
    }

    // Break: retention only runs when settings are edited, never after delivery.
    func testImmediateRetentionAppliesAfterDeliveryWithoutOpeningSettingsAgain() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client = harness.makeService()
        try await client.updatePreferences(.init(retentionPolicy: .immediately,
            transcriptionEnabled: false, transcriptionLocaleIdentifier: nil))
        _ = try await client.startRecording(source: .iphone)
        let stopped = try await client.stopRecording()
        let saved = try XCTUnwrap(stopped)
        _ = try await waitForNote(client: client, status: .sent)
        for _ in 0..<100 {
            if !FileManager.default.fileExists(atPath: harness.files.audioURL(for: saved.id).path) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.files.audioURL(for: saved.id).path))
    }

    // Break: changing retention to Immediately leaves delivered audio on disk,
    // or recovery mistakes intentionally expired audio for corruption.
    func testImmediateRetentionRemovesDeliveredAudioAndPreservesHistoryAcrossRestart() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client = harness.makeService()
        _ = try await client.startRecording(source: .iphone)
        let stopped = try await client.stopRecording()
        let saved = try XCTUnwrap(stopped)
        _ = try await waitForNote(client: client, status: .sent)

        try await client.updatePreferences(.init(retentionPolicy: .immediately,
            transcriptionEnabled: false, transcriptionLocaleIdentifier: nil))

        // Sent can be published before the title step releases the audio.
        // Retention intentionally waits for that owned workflow to finish.
        for _ in 0..<1000 {
            if !FileManager.default.fileExists(atPath: harness.files.audioURL(for: saved.id).path) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.files.audioURL(for: saved.id).path))
        let reopened = try SQLiteWhimStore.open(at: harness.databaseURL)
        let restarted = harness.makeService(store: reopened)
        try await restarted.maintain()
        let notes = try await restarted.listNotes(filter: .all)
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes.first?.id, saved.id)
        XCTAssertEqual(notes.first?.status, .sent)
        XCTAssertEqual(notes.first?.hasLocalAudio, false)
        XCTAssertNil(notes.first?.localError)
    }

    func testConcurrentSystemEntriesShareOneRecorderAndSession() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService()
        let runtime = WhimRuntime(make: { client })
        async let firstClient = runtime.service()
        async let secondClient = runtime.service()
        let (first, second) = try await (firstClient, secondClient)
        XCTAssertTrue(first === second)
        async let control = CaptureEntryService(client: first, source: .iphone).record()
        async let shortcut = CaptureEntryService(client: second, source: .iphone).record()
        let results = try await (control, shortcut)
        XCTAssertEqual(results.0, results.1)
        let starts = await harness.recorder.startCount
        XCTAssertEqual(starts, 1)
        try await client.discardRecording()
    }

    func testComplicationAttentionClearsWhenFailedNoteIsDeleted() async throws {
        let harness = try WhimFacadeHarness(responses: [HTTPResponse(statusCode: 403)])
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client = harness.makeService()
        let store = ComplicationStore(url: harness.root.appendingPathComponent("complication.json"))
        let publisher = ComplicationPublisher(client: client, store: store)
        _ = try await client.startRecording(source: .appleWatch)
        _ = try await client.stopRecording()
        let failed = try await waitForNote(client: client, status: .failed)
        try await publisher.refresh()
        XCTAssertTrue(try store.load().hasFailedNotes)
        try await client.delete(noteID: NoteID(rawValue: try XCTUnwrap(UUID(uuidString: try XCTUnwrap(failed).id))))
        try await publisher.refresh()
        XCTAssertFalse(try store.load().hasFailedNotes)
        XCTAssertFalse(try store.save(.idle), "Unchanged state must not request another widget reload")
    }

    // Break: complication state never reaches a separately opened extension store.
    func testComplicationPublishesCaptureAndClearsItAfterStop() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService()
        let url = harness.root.appendingPathComponent("complication.json")
        let publisher = ComplicationPublisher(client: client, store: ComplicationStore(url: url))
        let started = try await client.startRecording(source: .appleWatch)
        try await publisher.refresh()
        XCTAssertEqual(try ComplicationStore(url: url).load().recording, started)
        _ = try await client.stopRecording()
        try await publisher.refresh()
        XCTAssertNil(try ComplicationStore(url: url).load().recording)
        XCTAssertFalse(try ComplicationStore(url: url).load().hasFailedNotes)
    }

    // Break: a system Record invocation toggles or creates another session; Stop starts capture.
    func testSystemEntryReusesCaptureAndStopIsIdempotent() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService()
        let entry = CaptureEntryService(client: client, source: .iphone)
        let first = try await entry.record()
        guard case .recording(let recording) = first else { return XCTFail("Expected capture") }
        let second = try await entry.record()
        XCTAssertEqual(second, .recording(recording))
        _ = try await entry.stop()
        let repeatedStop = try await entry.stop()
        let active = try await client.activeRecording()
        XCTAssertNil(repeatedStop)
        XCTAssertNil(active)
        let notes = try await client.listNotes(filter: .all)
        XCTAssertEqual(notes.count, 1)
    }

    // Break: system invocation prompts for permission without presenting the app.
    func testSystemEntryRoutesMissingMicrophonePermissionToApp() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let permissions = DeniedFacadePermissions()
        let client = harness.makeService(permissions: permissions)
        let result = try await CaptureEntryService(client: client, source: .iphone).record()
        XCTAssertEqual(result, .openAppForMicrophonePermission)
        let active = try await client.activeRecording()
        let requests = await permissions.requests
        XCTAssertNil(active)
        XCTAssertEqual(requests, 0)
    }

    func testMaintenanceFailureDoesNotHideSavedNotesOrBlockLocalPlayback() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let original = harness.makeService(playback: FacadePlayback())
        _ = try await original.startRecording(source: .iphone)
        let stopped = try await original.stopRecording()
        let saved = try XCTUnwrap(stopped)
        _ = try await waitForNote(client: original, status: .sent)
        let orphan = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await harness.store.saveRecordingSession(orphan)
        try writeAudioFixture(to: harness.files.temporaryURL(for: orphan.id))
        let entered = expectation(description: "Recovery fails")
        entered.assertForOverFulfill = false
        let files = SuspendedRecoveryFiles(base: harness.files, entered: entered, failFinalization: true)
        files.release()
        let reopened = harness.makeService(playback: FacadePlayback(), recoveryFiles: files, recorder: FacadeRecorder())
        do { try await reopened.launch(); XCTFail("Expected injected maintenance failure") } catch { }
        await fulfillment(of: [entered], timeout: 1)
        let stored = try await harness.store.note(id: saved.id)
        XCTAssertNotNil(stored, "Saved metadata remains on device")
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.files.audioURL(for: saved.id).path))
        do {
            let history = try await reopened.listNotes(filter: .all)
            XCTAssertTrue(history.contains { $0.id == saved.id && $0.status == .sent })
        } catch { XCTFail("Maintenance failure hid saved Notes: \(error)") }
        _ = try await reopened.startRecording(source: .iphone)
        let latest = try await reopened.stopRecording()
        let newest = try XCTUnwrap(latest)
        for id in [saved.id, newest.id] {
            do {
                let playing = try await reopened.playNote(id)
                XCTAssertEqual(playing.noteID, id.rawValue.uuidString.lowercased())
                let detail = try await reopened.note(id: id)
                XCTAssertEqual(detail?.hasLocalAudio, true)
            } catch { XCTFail("Maintenance failure blocked local playback: \(error)") }
        }
    }

    func testResetRemainsAvailableAfterRecoveryFailure() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let old = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await harness.store.saveRecordingSession(old)
        try writeAudioFixture(to: harness.files.temporaryURL(for: old.id))
        let entered = expectation(description: "Recovery attempted")
        entered.assertForOverFulfill = false
        let files = SuspendedRecoveryFiles(base: harness.files, entered: entered, failFinalization: true)
        files.release()
        let client = harness.makeService(recoveryFiles: files)
        do { try await client.maintain(); XCTFail("Expected recovery failure") }
        catch { }
        await fulfillment(of: [entered], timeout: 1)
        try await client.reset()
        let notes = try await client.listNotes(filter: .all)
        XCTAssertTrue(notes.isEmpty)
        _ = try await client.startRecording(source: .iphone)
        let saved = try await client.stopRecording()
        XCTAssertNotNil(saved)
    }

    func testWebhookTestDoesNotHoldCaptureQueueDuringHTTP() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        try writeAudioFixture(to: harness.root.appendingPathComponent("test.m4a"))
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client = harness.makeService()
        _ = try await client.startRecording(source: .iphone)
        await harness.transport.suspendResponses()
        let test = Task { try await client.testWebhook() }
        await harness.transport.waitForRequestCount(1)
        let stopped = expectation(description: "Stop does not wait for webhook test HTTP")
        let stop = Task { _ = try await client.stopRecording(); stopped.fulfill() }
        await fulfillment(of: [stopped], timeout: 1)
        await harness.transport.resumeResponses()
        _ = try await test.value
        try await stop.value
    }

    func testSlowOptionalPermissionsDoNotBlockCapture() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let permissions = SuspendedOptionalPermissions()
        let client = harness.makeService(permissions: permissions)
        let settings = Task { try await client.settings() }
        await permissions.waitUntilBlocked()
        let captured = expectation(description: "Record and Stop do not wait for notification settings")
        let capture = Task {
            _ = try await client.startRecording(source: .iphone)
            let note = try await client.stopRecording()
            XCTAssertNotNil(note)
            captured.fulfill()
        }
        await fulfillment(of: [captured], timeout: 1)
        await permissions.release()
        _ = try await settings.value
        try await capture.value
    }

    func testCaptureFinishesWhileOldRecoveryIsSuspended() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let old = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await harness.store.saveRecordingSession(old)
        try writeAudioFixture(to: harness.files.temporaryURL(for: old.id))
        let entered = expectation(description: "Old audio inspection entered")
        let files = SuspendedRecoveryFiles(base: harness.files, entered: entered)
        let client = harness.makeService(recoveryFiles: files)
        let history = Task { try await client.maintain() }
        await fulfillment(of: [entered], timeout: 2)
        let captured = expectation(description: "Capture finishes before old audio inspection")
        let capture = Task {
            _ = try await client.startRecording(source: .iphone)
            let note = try await client.stopRecording()
            XCTAssertEqual(note?.requiresReview, false)
            captured.fulfill()
        }
        await fulfillment(of: [captured], timeout: 1)
        files.release()
        try await capture.value
        _ = try await history.value
        let recovered = try await client.note(id: old.noteID)
        XCTAssertEqual(recovered?.requiresReview, true)
    }

    // Break: enumerating existing audio keeps the new recording behind startup preparation.
    func testStartupAndCaptureFinishWhileRecoveryInventoryIsSuspended() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let entered = expectation(description: "Recovery inventory entered")
        let files = SuspendedRecoveryFiles(base: harness.files, entered: entered, blockInventory: true)
        let client = harness.makeService(recoveryFiles: files)
        let maintenance = Task { try await client.maintain() }
        await fulfillment(of: [entered], timeout: 2)
        let captured = expectation(description: "Startup, Record and Stop finish before inventory")
        let capture = Task {
            _ = try await client.startup()
            _ = try await client.startRecording(source: .iphone)
            let note = try await client.stopRecording()
            XCTAssertEqual(note?.requiresReview, false)
            captured.fulfill()
        }
        await fulfillment(of: [captured], timeout: 1)
        files.release()
        try await capture.value
        try await maintenance.value
    }

    func testRecoveryInventoryTakenDuringCaptureCannotRecoverTheLiveWriter() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService()
        let recording = try await client.startRecording(source: .iphone)
        try await client.maintain()
        let active = try await client.activeRecording()
        XCTAssertEqual(active?.sessionID, recording.sessionID)
        let saved = try await client.stopRecording()
        XCTAssertEqual(saved?.id.rawValue.uuidString.lowercased(), recording.noteID)
        XCTAssertEqual(saved?.requiresReview, false)
    }

    func testRetryDeliversSavedNoteWhileStartupRecoveryInventoryWaits() async throws {
        let harness = try WhimFacadeHarness(responses: [.init(statusCode: 400), .init(statusCode: 204)])
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let previousRun = harness.makeService()
        _ = try await previousRun.startRecording(source: .iphone)
        let saved = try await previousRun.stopRecording()
        let id = try XCTUnwrap(saved).id
        _ = try await waitForNote(client: previousRun, status: .failed)

        let entered = expectation(description: "Startup recovery is still reading its audio inventory")
        let files = SuspendedRecoveryFiles(base: harness.files, entered: entered, blockInventory: true)
        let client = harness.makeService(recoveryFiles: files)
        let recovery = Task { try await client.launch() }
        await fulfillment(of: [entered], timeout: 2)

        let delivered = expectation(description: "Retry completes while the inventory is suspended")
        let retry = Task {
            try await client.retry(noteID: id)
            delivered.fulfill()
        }
        await fulfillment(of: [delivered], timeout: 2)
        let note = try? await client.note(id: id)
        XCTAssertEqual(note?.status, .sent)
        files.release()
        try await retry.value
        try await recovery.value
    }

    func testSlowManualRetryDoesNotBlockStoppingAnActiveRecording() async throws {
        let harness = try WhimFacadeHarness(responses: [.init(statusCode: 400), .init(statusCode: 204)])
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client = harness.makeService()
        _ = try await client.startRecording(source: .appleWatch)
        let finalized = try await client.stopRecording()
        let old = try XCTUnwrap(finalized)
        _ = try await waitForNote(client: client, status: .failed)
        _ = try await client.startRecording(source: .appleWatch)
        await harness.transport.suspendResponses()
        let retry = Task { try await client.retry(noteID: old.id) }
        await harness.transport.waitForRequestCount(2)
        let stopped = expectation(description: "Stop completes while retry HTTP remains suspended")
        let stop = Task {
            let note = try await client.stopRecording()
            stopped.fulfill()
            return note
        }
        await fulfillment(of: [stopped], timeout: 1)
        await harness.transport.resumeResponses()
        _ = try await retry.value
        let saved = try await stop.value
        XCTAssertNotNil(saved)
    }

    func testDeleteAndResetCancelAndJoinPendingManualRetry() async throws {
        for reset in [false, true] {
            let harness = try WhimFacadeHarness(responses: [.init(statusCode: 400), .init(statusCode: 204)])
            defer { harness.remove() }
            _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
            let client = harness.makeService()
            _ = try await client.startRecording(source: .appleWatch)
            let finalized = try await client.stopRecording()
            let old = try XCTUnwrap(finalized)
            _ = try await waitForNote(client: client, status: .failed)
            await harness.transport.suspendResponses()
            let retry = Task { try await client.retry(noteID: old.id) }
            await harness.transport.waitForRequestCount(2)
            let deleted = expectation(description: "Deletion cancels the suspended retry")
            let deletion = Task {
                if reset { try await client.reset() } else { try await client.delete(noteID: old.id) }
                deleted.fulfill()
            }
            await fulfillment(of: [deleted], timeout: 1)
            await harness.transport.resumeResponses()
            _ = try? await retry.value
            try await deletion.value
            let remaining = try await client.listNotes(filter: .all)
            XCTAssertTrue(remaining.isEmpty)
            let cancellations = await harness.transport.cancellationCount
            XCTAssertEqual(cancellations, 1)
        }
    }

    func testReconnectDuringTranscriptionResumesQueuedDeliveryAfterWorkflowCompletes() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let connected = FacadeConnectivity()
        let transcriber = BlockingFacadeTranscriber()
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client = harness.makeService(transcriber: transcriber, isConnected: { await connected.read() })
        let events = FacadeEventProbe(stream: client.events())
        _ = try await client.startRecording(source: .iphone)
        let stopped = try await client.stopRecording()
        let note = try XCTUnwrap(stopped)
        await transcriber.waitUntilStarted()
        await connected.waitUntilRead()
        await connected.connect()
        try await client.resumeDelivery()
        try await client.resumeDelivery()
        transcriber.finish(with: "Recovered connectivity")

        let delivered = expectation(description: "pending reconnect reaches destination")
        Task { await events.waitForStatus(.sent, count: 1); delivered.fulfill() }
        await fulfillment(of: [delivered], timeout: 2)
        let requests = await harness.transport.requestCount
        XCTAssertEqual(requests, 1)
        let detail = try await client.note(id: note.id)
        XCTAssertEqual(detail?.status, .sent)
    }
    func testDetailDoesNotOfferPlaybackAfterLocalAudioDisappears() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService()
        _ = try await client.startRecording(source: .iphone)
        let finalized = try await client.stopRecording()
        let note = try XCTUnwrap(finalized)
        try harness.files.delete(noteID: note.id)
        let detail = try await client.note(id: note.id)
        XCTAssertFalse(try XCTUnwrap(detail).hasLocalAudio)
    }

    func testRecordDoesNotWaitForAnOlderNotesAudioValidation() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID()
        let url = harness.files.audioURL(for: id)
        try writeAudioFixture(to: url)
        _ = try await harness.store.saveFinalized(.init(id: id, recordingSessionID: .init(),
            title: "Older Note", titleSource: .timestamp, createdAt: harness.clock.now, duration: 1,
            source: .iphone, captureOutcome: .completed, requiresReview: false, audioURL: url))
        let decoding = expectation(description: "The older Note is being decoded")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let files = CountingAudioValidationFiles(base: harness.files, beforeValidation: {
            decoding.fulfill()
            release.wait()
        })
        let client: any WhimClient = harness.makeService(mediaFiles: files)
        let detail = Task { try await client.note(id: id) }
        await fulfillment(of: [decoding], timeout: 2)

        let captureStarted = expectation(description: "Record starts before decoding finishes")
        let capture = Task {
            let recording = try await client.startRecording(source: .iphone)
            captureStarted.fulfill()
            return recording
        }
        await fulfillment(of: [captureStarted], timeout: 2)
        // Even a readable replacement must earn its own validation.
        let audio = try Data(contentsOf: url)
        try audio.write(to: url, options: .atomic)
        release.signal()
        _ = try await capture.value
        let checked = try await detail.value
        XCTAssertEqual(checked?.hasLocalAudio, false)
        try await client.discardRecording()
    }

    func testRecordSupersedesPlayWhileAudioValidationIsPending() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID()
        let url = harness.files.audioURL(for: id)
        try writeAudioFixture(to: url)
        _ = try await harness.store.saveFinalized(.init(id: id, recordingSessionID: .init(),
            title: "Older Note", titleSource: .timestamp, createdAt: harness.clock.now, duration: 1,
            source: .iphone, captureOutcome: .completed, requiresReview: false, audioURL: url))
        let decoding = expectation(description: "Play is waiting for its audio check")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let files = CountingAudioValidationFiles(base: harness.files, beforeValidation: {
            decoding.fulfill()
            release.wait()
        })
        let client: any WhimClient = harness.makeService(playback: FacadePlayback(), mediaFiles: files)
        let play = Task { try await client.playNote(id) }
        await fulfillment(of: [decoding], timeout: 2)

        let captureFinished = expectation(description: "Record and Discard finish before the audio check")
        let capture = Task {
            _ = try await client.startRecording(source: .iphone)
            try await client.discardRecording()
            captureFinished.fulfill()
        }
        await fulfillment(of: [captureFinished], timeout: 2)
        release.signal()
        try await capture.value
        do {
            _ = try await play.value
            XCTFail("Play must stay canceled after recording has already ended")
        } catch is CancellationError {}
        let playing = await client.playbackSnapshot()
        XCTAssertNil(playing)
    }

    func testExpiredAudioIsNeverDecodedOrPlayedWhileDeletionIsPending() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID()
        let audioURL = harness.files.audioURL(for: id)
        try writeAudioFixture(to: audioURL)
        _ = try await harness.store.saveFinalized(.init(id: id, recordingSessionID: .init(),
            title: "Expired Note", titleSource: .timestamp, createdAt: harness.clock.now, duration: 1,
            source: .iphone, captureOutcome: .completed, requiresReview: false, audioURL: audioURL))
        _ = try await harness.store.apply(.receipt(.init(attemptID: .init(), noteID: id,
            receivedAt: harness.clock.now, statusCode: 204)), to: id)
        let expired = try await harness.store.markAudioExpired(noteID: id, at: harness.clock.now)
        XCTAssertTrue(expired)

        let files = CountingAudioValidationFiles(base: harness.files)
        let client = harness.makeService(playback: FacadePlayback(), mediaFiles: files)
        let detail = try await client.note(id: id)
        let waveform = try await client.waveform(noteID: id)
        XCTAssertEqual(detail?.hasLocalAudio, false)
        XCTAssertEqual(waveform, .unavailable)
        do {
            _ = try await client.playNote(id)
            XCTFail("Persisted expiry must take effect before physical deletion")
        } catch WhimServiceError.audioUnavailable {}
        XCTAssertEqual(files.validationCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
    }

    func testColdDetailAndPlayReuseRecoveryValidationUntilAudioChanges() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID()
        let url = harness.files.audioURL(for: id)
        try writeAudioFixture(to: url)
        _ = try await harness.store.saveFinalized(.init(id: id, recordingSessionID: .init(),
            title: "Previously verified Note", titleSource: .timestamp, createdAt: harness.clock.now, duration: 1,
            source: .iphone, captureOutcome: .completed, requiresReview: false, audioURL: url))
        try await RecoveryScanner(store: harness.store, files: harness.files).scan()

        let reopened: any WhimStore = try SQLiteWhimStore.open(at: harness.databaseURL)
        let files = CountingAudioValidationFiles(base: harness.files)
        let detailClient = harness.makeService(store: reopened, mediaFiles: files)
        let detail = try await detailClient.note(id: id)
        XCTAssertEqual(detail?.hasLocalAudio, true)
        XCTAssertEqual(files.validationCount, 0, "Detail reuses the saved validation on its first read")

        let player = harness.makeService(playback: FacadePlayback(), store: reopened, mediaFiles: files)
        let playing = try await player.playNote(id)
        XCTAssertTrue(playing.isPlaying)
        XCTAssertEqual(files.validationCount, 0, "Play can also be the first action after relaunch")
        await player.stopPlayback()

        let original = try Data(contentsOf: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let writer = try FileHandle(forWritingTo: url)
        try writer.write(contentsOf: Data(repeating: 0, count: original.count))
        try writer.close()
        let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)

        let coldPlayer = harness.makeService(playback: FacadePlayback(), store: reopened, mediaFiles: files)
        do {
            _ = try await coldPlayer.playNote(id)
            XCTFail("The persisted validation must not authorize playback after an in-place replacement")
        } catch WhimServiceError.audioUnavailable {}
        XCTAssertEqual(files.validationCount, 1)
    }

    func testPlayAndWaveformReadAudioWithoutDecodingDeliveryHistory() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID()
        let url = harness.files.audioURL(for: id)
        try writeAudioFixture(to: url)
        _ = try await harness.store.saveFinalized(.init(id: id, recordingSessionID: .init(),
            title: "Delivered Note", titleSource: .timestamp, createdAt: harness.clock.now, duration: 1,
            source: .iphone, captureOutcome: .completed, requiresReview: false, audioURL: url))
        let attemptID = AttemptID()
        _ = try await harness.store.apply(.receipt(.init(attemptID: attemptID, noteID: id,
            receivedAt: harness.clock.now, statusCode: 204)), to: id)
        try await DatabaseQueue(path: harness.databaseURL.path).write { db in
            try db.execute(sql: "UPDATE attempts SET metadata = ? WHERE id = ?",
                arguments: [Data("Invalid archived Attempt".utf8), attemptID.rawValue.uuidString])
        }

        let client = harness.makeService(playback: FacadePlayback())
        let playback = try await client.playNote(id)
        XCTAssertTrue(playback.isPlaying)
        await client.stopPlayback()
        let waveform = try await client.waveform(noteID: id)
        guard case .samples(let samples) = waveform else { return XCTFail("Expected waveform from valid audio") }
        XCTAssertEqual(samples.count, 64)
    }

    func testWaveformReusesSavedSamplesAcrossReopenUntilAudioChanges() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID()
        let url = harness.files.audioURL(for: id)
        try writeAudioFixture(to: url)
        _ = try await harness.store.saveFinalized(.init(id: id, recordingSessionID: .init(),
            title: "Note with waveform", titleSource: .timestamp, createdAt: harness.clock.now, duration: 1,
            source: .iphone, captureOutcome: .completed, requiresReview: false, audioURL: url))

        let original = CountingPersistableWaveform(peak: 0.25)
        let first = try await harness.makeService(waveform: original).waveform(noteID: id)
        XCTAssertEqual(first, .samples(Array(repeating: 0.25, count: 64)))

        let reopened: any WhimStore = try SQLiteWhimStore.open(at: harness.databaseURL)
        let replacement = CountingPersistableWaveform(peak: 0.75)
        let cached = try await harness.makeService(store: reopened, waveform: replacement).waveform(noteID: id)
        let cachedDecodes = await replacement.decodeCount
        XCTAssertEqual(cached, first)
        XCTAssertEqual(cachedDecodes, 0)

        let contents = try Data(contentsOf: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let writer = try FileHandle(forWritingTo: url)
        try writer.write(contentsOf: contents)
        try writer.close()
        let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)

        let changed = try await harness.makeService(store: reopened, waveform: replacement).waveform(noteID: id)
        let changedDecodes = await replacement.decodeCount
        XCTAssertEqual(changed, .samples(Array(repeating: 0.75, count: 64)))
        XCTAssertEqual(changedDecodes, 1)
    }

    func testMediaActionsReuseSavedWaveformValidationAcrossLaunchesUntilAudioChanges() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let files = CountingAudioValidationFiles(base: harness.files)
        let client = harness.makeService(playback: FacadePlayback(), mediaFiles: files)
        _ = try await client.startRecording(source: .iphone)
        let saved = try await client.stopRecording()
        let id = try XCTUnwrap(saved?.id)
        let audioURL = harness.files.audioURL(for: id)

        let waveform = try await client.waveform(noteID: id)
        guard case .samples = waveform else { return XCTFail("Expected waveform from valid audio") }
        let reopened: any WhimStore = try SQLiteWhimStore.open(at: harness.databaseURL)
        let detail = try await harness.makeService(store: reopened, mediaFiles: files).note(id: id)
        let reopenedClient = harness.makeService(playback: FacadePlayback(), store: reopened, mediaFiles: files)
        let playback = try await reopenedClient.playNote(id)
        XCTAssertEqual(detail?.hasLocalAudio, true)
        XCTAssertTrue(playback.isPlaying)
        XCTAssertEqual(files.validationCount, 0, "The waveform already decoded the file")
        await reopenedClient.stopPlayback()

        let original = try Data(contentsOf: audioURL)
        let attributes = try FileManager.default.attributesOfItem(atPath: audioURL.path)
        let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
        try Data(repeating: 0, count: original.count).write(to: audioURL)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: audioURL.path)
        do {
            _ = try await reopenedClient.playNote(id)
            XCTFail("Corrupted audio must be checked again even if its size and modification date match")
        } catch WhimServiceError.audioUnavailable {}
        XCTAssertEqual(files.validationCount, 1)
    }
    func testOfflineQueuedNoteResumesOnceOnConnectivityWake() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let connected = FacadeConnectivity()
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client = harness.makeService(isConnected: { await connected.value })
        _ = try await client.startRecording(source: .iphone)
        let stopped = try await client.stopRecording()
        let note = try XCTUnwrap(stopped)
        try await Task.sleep(for: .milliseconds(30))
        let offline = try await client.note(id: note.id)
        XCTAssertEqual(offline?.status, .queued)
        XCTAssertEqual(offline?.attempts.count, 0)
        await connected.connect()
        try await client.resumeDelivery()
        try await client.resumeDelivery()
        await harness.transport.waitForRequestCount(1)
        try await Task.sleep(for: .milliseconds(30))
        let delivered = try await client.note(id: note.id)
        XCTAssertEqual(delivered?.status, .sent)
        let requests = await harness.transport.requestCount
        XCTAssertEqual(requests, 1)
    }
    func testPlaybackStopsBeforeCaptureAndCannotRestartDuringCapture() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService(playback: FacadePlayback())
        _ = try await client.startRecording(source: .iphone)
        let note = try await client.stopRecording()
        let id = try XCTUnwrap(note).id
        _ = try await client.playNote(id)
        let playing = await client.playbackSnapshot()
        XCTAssertEqual(playing?.noteID, id.rawValue.uuidString.lowercased())
        _ = try await client.startRecording(source: .iphone)
        let stopped = await client.playbackSnapshot()
        XCTAssertNil(stopped)
        do { _ = try await client.playNote(id); XCTFail("Cannot play while capturing") }
        catch { XCTAssertEqual(error as? WhimServiceError, .recordingActive) }
        try await client.discardRecording()
        _ = try await client.playNote(id)
        try await client.delete(noteID: id)
        let deleted = await client.playbackSnapshot()
        XCTAssertNil(deleted)
    }
    func testDeniedMicrophoneIsNotRequestedAgainOrAllowedToCapture() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let permissions = DeniedFacadePermissions()
        let client = harness.makeService(permissions: permissions)
        let status = try await client.requestPermission(.microphone)
        XCTAssertEqual(status, .denied)
        do { _ = try await client.startRecording(source: .iphone); XCTFail("Denied capture must fail") }
        catch { XCTAssertEqual(error as? WhimServiceError, .permissionDenied) }
        let requests = await permissions.requests
        XCTAssertEqual(requests, 0)
    }
    func testOnboardingCompletionPersistsAndResetClearsLocalLifecycle() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService()
        try await client.completeOnboarding()
        let completed = try await client.settings()
        XCTAssertTrue(completed.onboardingCompleted)
        try await client.reset()
        let reset = try await client.settings()
        XCTAssertFalse(reset.onboardingCompleted)
    }
    func testWebhookSaveUpdatesSetupRequiredNoteWithoutReadingDeliveredHistory() async throws {
        let harness = try WhimFacadeHarness(); defer { harness.remove() }
        let client = harness.makeService()
        try await client.launch()
        let now = harness.clock.now
        let pending = NoteID(), delivered = NoteID()
        for id in [pending, delivered] {
            _ = try await harness.store.saveFinalized(.init(id: id, recordingSessionID: .init(), title: "Note",
                titleSource: .timestamp, createdAt: now, duration: 2, source: .iphone,
                captureOutcome: .completed, requiresReview: false, audioURL: harness.files.audioURL(for: id)))
        }
        _ = try await harness.store.apply(.receipt(.init(attemptID: .init(), noteID: delivered,
            receivedAt: now, statusCode: 204)), to: delivered)
        try await DatabaseQueue(path: harness.databaseURL.path).write { db in
            try db.execute(sql: "UPDATE notes SET metadata = ? WHERE id = ?",
                arguments: [Data([0]), delivered.rawValue.uuidString])
        }

        let updated = expectation(description: "The Note awaiting setup becomes queued")
        let events = client.events()
        let observer = Task {
            for await event in events where event.note?.id == pending && event.note?.status == .queued {
                updated.fulfill()
                break
            }
        }
        defer { observer.cancel() }
        let result = try await client.patchWebhook(.init(endpoint: "https://example.com/new"))
        XCTAssertEqual(result.setupRequiredCount, 1)
        XCTAssertEqual(result.failedCount, 0)
        await fulfillment(of: [updated], timeout: 2)
    }

    func testWebhookPatchFinishesWhileStartupRecoveryInventoryWaits() async throws {
        let harness = try WhimFacadeHarness(); defer { harness.remove() }
        let entered = expectation(description: "Startup recovery is still reading its audio inventory")
        let files = SuspendedRecoveryFiles(base: harness.files, entered: entered, blockInventory: true)
        let client = harness.makeService(recoveryFiles: files)
        let recovery = Task { try await client.launch() }
        await fulfillment(of: [entered], timeout: 2)

        let finished = expectation(description: "Webhook Save finishes while recovery waits")
        let save = Task {
            let result = try await client.patchWebhook(.init(endpoint: "https://example.com/settings"))
            finished.fulfill()
            return result
        }
        await fulfillment(of: [finished], timeout: 2)
        let settings = try await client.settings()
        XCTAssertEqual(settings.webhook?.destination.path, "/settings")
        files.release()
        _ = try await save.value
        try await recovery.value
    }

    func testWebhookPatchFinishesAndAllowsRecordingWhileWatchPublishingWaits() async throws {
        let harness = try WhimFacadeHarness(); defer { harness.remove() }
        let watchCredentials = FacadeCredentials()
        let transport = RetentionPeerTransport()
        let peer = try ConnectivityMergeService(store: harness.store, files: harness.files, databaseURL: harness.databaseURL,
            root: harness.root.appendingPathComponent("Peer"), device: .iphone, credentials: watchCredentials,
            transport: transport)
        let client = harness.makeService(peer: peer)
        try await client.launch()

        let publishing = expectation(description: "Watch publishing waits for its credential lookup")
        await watchCredentials.suspendReads(entered: publishing)
        transport.connect()
        let saved = expectation(description: "Webhook Save finishes while Watch publishing waits")
        let save = Task {
            let result = try await client.patchWebhook(.init(endpoint: "https://example.com/new"))
            saved.fulfill()
            return result
        }
        await fulfillment(of: [publishing], timeout: 2)

        let started = expectation(description: "Record starts while Watch publishing waits")
        let record = Task {
            _ = try await client.startRecording(source: .iphone)
            started.fulfill()
        }
        await fulfillment(of: [saved, started], timeout: 2)
        let settings = try await client.settings()
        XCTAssertEqual(settings.webhook?.destination.path, "/new")
        await watchCredentials.resumeReads()
        let result = try await save.value
        XCTAssertEqual(settings.webhook?.revisionID, result.revisionID)
        try await record.value
        try await client.discardRecording()
    }

    func testSettingsReadAndPatchPreserveMaskedSecretsAndEndpointQuery() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService()
        _ = try await client.updateWebhook(.init(endpoint: "https://example.com/whim?key=private",
            bearerToken: "bearer-private", hmacSecret: "hmac-private",
            customHeaders: [.init(name: "X-Secret", value: "header-private", isSecret: true)]))
        _ = try await client.patchWebhook(.init(bearerToken: .init(action: .preserve)))
        let settings = try await client.settings()
        let encoded = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        XCTAssertTrue(settings.webhook?.hasBearerToken == true)
        XCTAssertTrue(settings.webhook?.hasHMACSecret == true)
        XCTAssertEqual(settings.webhook?.destination.path, "/whim")
        XCTAssertFalse(encoded.contains("private"))
        let revision = try await harness.store.latestConfigurationRevision()
        let credentials = try await harness.credentials.credentials(for: XCTUnwrap(revision).id)
        XCTAssertEqual(credentials?.endpoint.absoluteString, "https://example.com/whim?key=private")
        XCTAssertEqual(credentials?.bearerToken, "bearer-private")
        XCTAssertEqual(settings.watch.availability, "unavailable")
    }
    func testEventSubscriptionCancellationDoesNotTerminateFutureSubscriptions() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client: any WhimClient = harness.makeService()
        let firstStream = client.events()
        let first = Task { for await _ in firstStream { } }
        first.cancel()
        await first.value
        let secondStream = client.events()
        let received = Task { () -> WhimEvent? in
            for await event in secondStream { return event }
            return nil
        }

        _ = try await client.startRecording(source: .iphone)
        let event = await received.value

        XCTAssertEqual(event?.type, .recordingStarted)
    }

    func testUserDefaultsPreferencesPersistAcrossInstancesAndResetTruthfully() async throws {
        let suite = "app.whim.tests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let input = PreferenceInput(retentionPolicy: .ninetyDays, transcriptionEnabled: false,
            transcriptionLocaleIdentifier: "es-ES")
        try UserDefaultsPreferenceStore(suiteName: suite).save(input)

        let reopened = try UserDefaultsPreferenceStore(suiteName: suite).load()
        try UserDefaultsPreferenceStore(suiteName: suite).reset()
        let reset = try UserDefaultsPreferenceStore(suiteName: suite).load()

        XCTAssertEqual(reopened, input)
        XCTAssertEqual(reset, .default)
    }
    func testRecoveredNoteWaitsForExplicitSendThroughPublicClient() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let session = RecordingSession(id: RecordingSessionID(), noteID: NoteID(),
            createdAt: Date(timeIntervalSince1970: 1_000), source: .iphone)
        try await harness.store.saveRecordingSession(session)
        try writeAudioFixture(to: harness.files.temporaryURL(for: session.id))
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"),
            now: Date(timeIntervalSince1970: 1_000))
        let client: any WhimClient = harness.makeService()

        try await client.maintain()
        let recovered = try await client.listNotes(filter: .all)
        let requestsBeforeReview = await harness.transport.requestCount
        try await client.sendRecovered(noteID: session.noteID)
        let requestsAfterSend = await harness.transport.requestCount
        let sent = try await client.note(id: session.noteID)

        XCTAssertEqual(recovered.first?.requiresReview, true)
        XCTAssertEqual(requestsBeforeReview, 0)
        XCTAssertEqual(requestsAfterSend, 1)
        XCTAssertEqual(sent?.status, .sent)
    }

    func testConfigurationFailureIsLoggedWithoutCreatingANoteAndSurvivesReopen() async throws {
        let harness = try WhimFacadeHarness(responses: [HTTPResponse(statusCode: 401, body: Data("Token abc rejected".utf8))])
        defer { harness.remove() }
        try Data("fixture".utf8).write(to: harness.root.appendingPathComponent("test.m4a"))
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/receive?token=abc"))
        let client = harness.makeService()
        let result = try await client.testWebhook()
        XCTAssertFalse(result.passed)
        let reopened = try SQLiteWhimStore.open(at: harness.databaseURL)
        let errors = try await harness.makeService(store: reopened).webhookErrors()
        XCTAssertEqual(errors.count, 1)
        XCTAssertEqual(errors.first?.noteTitle, "Configuration test")
        XCTAssertEqual(errors.first?.responseStatusCode, 401)
        XCTAssertEqual(errors.first?.message, "Token <redacted> rejected")
        let notes = try await client.listNotes(filter: .all)
        XCTAssertTrue(notes.isEmpty)
    }

    func testWebhookErrorsDoNotReadEachNoteInHistory() async throws {
        let h = try WhimFacadeHarness()
        defer { h.remove() }
        let now = h.clock.now
        let endpoint = SanitizedEndpoint(scheme: "https", host: "example.com", path: "/whim")
        let revision = ConfigurationRevision(id: ConfigurationRevisionID(), changedAt: now, endpoint: endpoint)
        try await h.store.saveConfigurationRevision(revision)
        let failedID = NoteID()
        for offset in 0..<200 {
            let id = offset == 0 ? failedID : NoteID()
            _ = try await h.store.saveFinalized(.init(id: id, recordingSessionID: RecordingSessionID(),
                title: "Note \(offset)", titleSource: .timestamp, createdAt: now, duration: 2,
                source: .iphone, captureOutcome: .completed, requiresReview: false, audioURL: h.files.audioURL(for: id)))
            if offset != 0 {
                _ = try await h.store.apply(.receipt(.init(attemptID: AttemptID(), noteID: id,
                    receivedAt: now, statusCode: 204)), to: id)
            }
        }
        let attempt = Attempt(noteID: failedID, configurationRevisionID: revision.id, device: .appleWatch,
            endpoint: endpoint, startedAt: now)
        _ = try await h.store.apply(.attemptFailed(.init(attempt: attempt, failedAt: now,
            reason: .httpStatus(400), responseExcerpt: "Audio rejected")), to: failedID)
        _ = try await h.store.apply(.receipt(.init(attemptID: AttemptID(), noteID: failedID,
            receivedAt: now, statusCode: 204)), to: failedID)
        try await h.store.updateTitle(noteID: failedID, title: "Renamed Note", source: .transcription)
        let configurationError = WebhookErrorProjection(testID: "config-failure", failedAt: now.addingTimeInterval(1),
            destination: endpoint, statusCode: 422, message: "Configuration rejected")
        try await h.store.saveConfigurationTestError(configurationError)

        let selects = Mutex(0)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            db.trace { event in
                let sql = event.description
                if sql.hasPrefix("SELECT"), !sql.contains("FROM sqlite_master") {
                    selects.withLock { $0 += 1 }
                }
            }
        }
        let store = try SQLiteWhimStore(database: DatabaseQueue(path: h.databaseURL.path, configuration: configuration), now: { now })
        let errors = try await h.makeService(store: store).webhookErrors()

        XCTAssertEqual(errors.map(\.attemptID), [configurationError.attemptID, attempt.id.rawValue.uuidString.lowercased()])
        XCTAssertEqual(errors.last?.noteTitle, "Renamed Note")
        XCTAssertEqual(errors.last?.device, .appleWatch)
        XCTAssertEqual(errors.last?.message, "Audio rejected")
        XCTAssertLessThanOrEqual(selects.withLock { $0 }, 3)
    }

    func testWebhookErrorsListReceivedFailureMessagesNewestFirst() async throws {
        let harness = try WhimFacadeHarness(responses: [
            HTTPResponse(statusCode: 400, body: Data("Missing field: event".utf8)),
            HTTPResponse(statusCode: 422, body: Data("Audio rejected".utf8)),
        ])
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim?token=abc"))
        let client = harness.makeService()
        _ = try await client.startRecording(source: .iphone)
        _ = try await client.stopRecording()
        let failed = try await waitForNote(client: client, status: .failed)
        let noteID = NoteID(rawValue: try XCTUnwrap(UUID(uuidString: try XCTUnwrap(failed).id)))
        harness.clock.advance(by: 60)
        try await client.retry(noteID: noteID)

        let errors = try await client.webhookErrors()

        XCTAssertEqual(errors.map(\.responseStatusCode), [422, 400])
        XCTAssertEqual(errors.map(\.message), ["Audio rejected", "Missing field: event"])
        XCTAssertEqual(errors.first?.noteID, failed?.id)
        XCTAssertEqual(errors.first?.noteTitle, failed?.title)
        XCTAssertEqual(errors.first?.destination.host, "example.com")
        XCTAssertEqual(errors.first?.destination.path, "/whim")
        XCTAssertEqual(errors.first?.failedAt, harness.clock.now)
        try await client.delete(noteID: noteID)
        let afterDeletion = try await client.webhookErrors()
        XCTAssertEqual(afterDeletion, [])
    }

    func testSentAttemptDetailSurvivesReceiptReductionAndStoreReopen() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let session = RecordingSession(id: RecordingSessionID(), noteID: NoteID(),
            createdAt: Date(timeIntervalSince1970: 1_000), source: .iphone)
        try await harness.store.saveRecordingSession(session)
        try writeAudioFixture(to: harness.files.temporaryURL(for: session.id))
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"),
            now: Date(timeIntervalSince1970: 1_000))
        let persistedRevision = try await harness.store.latestConfigurationRevision()
        let revision = try XCTUnwrap(persistedRevision)
        let client: any WhimClient = harness.makeService()
        _ = try await client.listNotes(filter: .all)

        try await client.sendRecovered(noteID: session.noteID)
        let persistedAttempts = try await harness.store.deliveryAttempts(noteID: session.noteID)
        let live = try await client.note(id: session.noteID)
        let attemptReads = Mutex(0)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            db.trace { event in
                if event.description.contains("FROM attempts WHERE note_id") { attemptReads.withLock { $0 += 1 } }
            }
        }
        let reopenedStore = try SQLiteWhimStore(database: DatabaseQueue(path: harness.databaseURL.path, configuration: configuration),
            now: { harness.clock.now })
        let reopenedClient: any WhimClient = harness.makeService(store: reopenedStore)
        let reopened = try await reopenedClient.note(id: session.noteID)

        XCTAssertEqual(attemptReads.withLock { $0 }, 1, "Note detail reuses the Attempt rows read for delivery status")
        XCTAssertEqual(persistedAttempts.count, 1)
        for detail in [live, reopened] {
            XCTAssertEqual(detail?.attempts.count, 1)
            XCTAssertEqual(detail?.attempts.first?.outcome, .sent)
            XCTAssertEqual(detail?.attempts.first?.configurationRevisionID,
                revision.id.rawValue.uuidString.lowercased())
            XCTAssertEqual(detail?.attempts.first?.destination.host, "example.com")
            XCTAssertEqual(detail?.attempts.first?.responseStatusCode, 204)
        }
    }

    func testStopReturnsPromptlyWhileDeliveryAndOneSharedTitleJobContinue() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let transcriber = BlockingFacadeTranscriber()
        await harness.transport.suspendResponses()
        let client: any WhimClient = harness.makeService(transcriber: transcriber)
        let events = FacadeEventProbe(stream: client.events())
        _ = try await client.startRecording(source: .iphone)

        let stopping = Task { try await client.stopRecording() }
        await transcriber.waitUntilStarted()
        await harness.transport.waitForRequestCount(1)
        let completed = expectation(description: "stop returns after finalization")
        Task { _ = try? await stopping.value; completed.fulfill() }
        await fulfillment(of: [completed], timeout: 0.2)
        let transcriptionCount = transcriber.callCount
        let transportCount = await harness.transport.requestCount
        await events.waitForStatus(.sending, count: 1)
        await harness.transport.resumeResponses()
        let stopped = try await stopping.value
        transcriber.finish(with: "A later local title")

        XCTAssertEqual(transcriptionCount, 1)
        XCTAssertEqual(transportCount, 1)
        XCTAssertEqual(stopped?.status, .queued)
    }

    func testDeliveryStartsWhileWatchConfigurationLookupIsSuspended() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        _ = try await h.configuration.save(.init(endpoint: "https://example.com/whim"))
        let peerCredentials = FacadeCredentials()
        let peerTransport = RetentionPeerTransport(); peerTransport.connect()
        let peer = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: peerCredentials, transport: peerTransport)
        let client = h.makeService(peer: peer)
        let peerBlocked = expectation(description: "Watch sync is waiting for its configuration lookup")
        await peerCredentials.suspendReads(entered: peerBlocked)
        await h.transport.suspendResponses()
        _ = try await client.startRecording(source: .iphone)
        _ = try await client.stopRecording()

        let requestStarted = expectation(description: "Delivery starts while the Watch lookup is pending")
        let observed = Task {
            await h.transport.waitForRequestCount(1)
            requestStarted.fulfill()
        }
        await fulfillment(of: [peerBlocked, requestStarted], timeout: 2)
        await peerCredentials.resumeReads()
        await h.transport.resumeResponses()
        await observed.value
        try await client.maintain()
    }

    func testReceiptPublishesSentWhileWatchConfigurationLookupIsSuspended() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        _ = try await h.configuration.save(.init(endpoint: "https://example.com/whim"))
        let peerCredentials = FacadeCredentials()
        let peerTransport = RetentionPeerTransport(); peerTransport.connect()
        let peer = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: peerCredentials, transport: peerTransport)
        let client = h.makeService(peer: peer)
        await h.transport.suspendResponses()
        let stream = client.events()
        _ = try await client.startRecording(source: .iphone)
        let stopped = try await client.stopRecording()
        let saved = try XCTUnwrap(stopped)
        await h.transport.waitForRequestCount(1)

        let peerBlocked = expectation(description: "Watch sync is waiting for its configuration lookup")
        await peerCredentials.suspendReads(entered: peerBlocked)
        let sent = expectation(description: "The locally saved Note already shows Sent")
        let observation = Task {
            for await event in stream where event.type == .noteChanged {
                if event.note?.id == saved.id, event.note?.status == .sent {
                    sent.fulfill()
                    break
                }
            }
        }
        await h.transport.resumeResponses()
        await fulfillment(of: [peerBlocked, sent], timeout: 2)
        await peerCredentials.resumeReads()
        observation.cancel()
        await observation.value
        try await client.maintain()
        XCTAssertTrue(peerTransport.states.contains {
            if case .receipt(let receipt) = $0.payload { return receipt.noteID == saved.id }
            return false
        })
    }

    func testReceiptPublishesSentWhileMaintenanceIsSchedulingBackgroundWork() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        await harness.transport.suspendResponses()
        let scheduling = expectation(description: "Maintenance reached the background scheduler")
        let background = SuspendedBackgroundScheduler(entered: scheduling)
        let client = harness.makeService(background: background)
        let stream = client.events()
        _ = try await client.startRecording(source: .iphone)
        let stopped = try await client.stopRecording()
        let saved = try XCTUnwrap(stopped)
        await fulfillment(of: [scheduling], timeout: 2)

        let sent = expectation(description: "The saved Note shows Sent while maintenance is suspended")
        let observation = Task {
            for await event in stream where event.type == .noteChanged {
                if event.note?.id == saved.id, event.note?.status == .sent {
                    sent.fulfill()
                    break
                }
            }
        }
        await harness.transport.resumeResponses()
        await fulfillment(of: [sent], timeout: 2)
        observation.cancel()
        await observation.value
        await background.release()
        try await client.maintain()
    }

    func testScheduledAttemptPublishesSendingBeforeTransportCompletes() async throws {
        let harness = try WhimFacadeHarness(responses: [
            HTTPResponse(statusCode: 500), HTTPResponse(statusCode: 204),
        ])
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        await harness.transport.suspendResponses()
        let client: any WhimClient = harness.makeService()
        let events = FacadeEventProbe(stream: client.events())
        _ = try await client.startRecording(source: .iphone)
        _ = try await client.stopRecording()
        await events.waitForStatus(.sending, count: 1)
        await harness.transport.resumeResponses()
        await harness.scheduler.waitForCount(1)

        harness.clock.advance(by: 61)
        await harness.transport.suspendResponses()
        let scheduled = Task { try await harness.scheduler.runNext() }
        await harness.transport.waitForRequestCount(2)
        await events.waitForStatus(.sending, count: 2)
        let whileBlocked = try await client.listNotes(filter: .all).first
        await harness.transport.resumeResponses()
        try await scheduled.value

        XCTAssertEqual(whileBlocked?.status, .sending)
    }

    func testAutomaticDeliveryPreparationFailureBecomesSanitizedFailedProjection() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let builder = WebhookRequestBuilder(makeBodyFileURL: { _ in throw POSIXError(.ENOSPC) })
        let client: any WhimClient = harness.makeService(requestBuilder: builder)
        let events = FacadeEventProbe(stream: client.events())
        _ = try await client.startRecording(source: .iphone)
        let stopped = try await client.stopRecording()

        await events.waitForWorkflowError(.deliveryPreparationFailed)
        let failed = try await client.note(id: try XCTUnwrap(stopped?.id))

        XCTAssertEqual(failed?.status, .failed)
        XCTAssertEqual(failed?.workflowError, .deliveryPreparationFailed)
        XCTAssertTrue(failed?.attempts.isEmpty == true)
        let requestCount = await harness.transport.requestCount
        XCTAssertEqual(requestCount, 0)
    }

    // Break: a known HTTP outcome whose local write fails remains Sending and Retry cannot recover it.
    func testKnownHTTPOutcomeWriteFailureIsActionableWithoutDuplicateTransport() async throws {
        for statusCode in [204, 400] {
            let harness = try WhimFacadeHarness(responses: [HTTPResponse(statusCode: statusCode)])
            defer { harness.remove() }
            _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
            var injectionConfiguration = Configuration()
            injectionConfiguration.busyMode = .timeout(5)
            let injector = try DatabaseQueue(path: harness.databaseURL.path, configuration: injectionConfiguration)
            let trigger = statusCode == 204 ? "fail_receipt_outcome" : "fail_failure_outcome"
            let target = statusCode == 204
                ? "BEFORE INSERT ON receipts"
                : "BEFORE UPDATE OF failure ON attempts WHEN NEW.failure IS NOT NULL"
            try await injector.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER \(trigger) \(target)
                    BEGIN SELECT RAISE(ABORT, 'injected known outcome write failure'); END
                    """)
            }
            let client: any WhimClient = harness.makeService()
            let events = FacadeEventProbe(stream: client.events())
            _ = try await client.startRecording(source: .iphone)
            let stopped = try await client.stopRecording()
            let noteID = try XCTUnwrap(stopped?.id)

            await events.waitForWorkflowError(.deliveryPersistenceFailed)
            let actionable = try await client.note(id: noteID)
            XCTAssertEqual(actionable?.status, .failed, "HTTP \(statusCode)")
            XCTAssertEqual(actionable?.workflowError, .deliveryPersistenceFailed, "HTTP \(statusCode)")
            XCTAssertEqual(actionable?.attempts.map(\.outcome), [.sending], "HTTP \(statusCode)")
            let requestCountAfterFailure = await harness.transport.requestCount
            XCTAssertEqual(requestCountAfterFailure, 1, "HTTP \(statusCode)")

            try await injector.write { db in try db.execute(sql: "DROP TRIGGER \(trigger)") }
            try await client.retry(noteID: noteID)
            let recovered = try await client.note(id: noteID)

            XCTAssertNil(recovered?.workflowError, "HTTP \(statusCode)")
            XCTAssertEqual(recovered?.status, statusCode == 204 ? .sent : .failed, "HTTP \(statusCode)")
            XCTAssertEqual(recovered?.attempts.map(\.outcome), [statusCode == 204 ? .sent : .failed],
                "HTTP \(statusCode)")
            XCTAssertEqual(recovered?.attempts.first?.responseStatusCode, statusCode, "HTTP \(statusCode)")
            let requestCountAfterRecovery = await harness.transport.requestCount
            XCTAssertEqual(requestCountAfterRecovery, 1, "HTTP \(statusCode)")
            try await client.reset()
        }
    }

    func testInterruptionFinalizationStartsWorkflowAndPublishesResult() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client: any WhimClient = harness.makeService()
        let stream = client.events()
        _ = try await client.startRecording(source: .iphone)

        await harness.recorder.emit(.interruption)
        let sent = try await waitForNote(client: client, status: .sent)
        let events = await collectEvents(stream, until: .noteChanged)
        let requestCount = await harness.transport.requestCount

        XCTAssertEqual(sent?.status, .sent)
        XCTAssertEqual(requestCount, 1)
        XCTAssertTrue(events.contains { $0.type == .recordingStopped })
        XCTAssertTrue(events.contains { $0.type == .noteChanged })
    }

    func testSameDeviceCommandsStaySerializedAcrossPreferenceAwait() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let preferences = BlockingFacadePreferences()
        let client: any WhimClient = harness.makeService(preferences: preferences)
        let update = Task { try await client.updatePreferences(.init(retentionPolicy: .sevenDays,
            transcriptionEnabled: false, transcriptionLocaleIdentifier: nil)) }
        await preferences.waitUntilSaving()

        let start = Task { try await client.startRecording(source: .iphone) }
        for _ in 0..<20 { await Task.yield() }
        let startsWhilePreferenceSuspended = await harness.recorder.startCount
        await preferences.finishSaving()
        try await update.value
        _ = try await start.value

        XCTAssertEqual(startsWhilePreferenceSuspended, 0)
    }

    func testResetActuallyRemovesLocalStateCredentialsAudioAndPreferences() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let session = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await harness.store.saveRecordingSession(session)
        try writeAudioFixture(to: harness.files.temporaryURL(for: session.id))
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client: any WhimClient = harness.makeService()
        _ = try await client.listNotes(filter: .all)
        try await client.updatePreferences(.init(retentionPolicy: .never, transcriptionEnabled: false,
            transcriptionLocaleIdentifier: "es-ES"))

        try await client.reset()

        let remaining = try await client.listNotes(filter: .all)
        let credentialCount = await harness.credentials.count
        let preferences = await harness.preferences.load()
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertEqual(credentialCount, 0)
        XCTAssertEqual(preferences, .default)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.files.audioURL(for: session.noteID).path))
    }

    func testResetCancelsAndJoinsInFlightWorkflowBeforeDeleting() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        await harness.transport.suspendResponses()
        let transcriber = BlockingFacadeTranscriber()
        let client: any WhimClient = harness.makeService(transcriber: transcriber)
        _ = try await client.startRecording(source: .iphone)
        let projection = try await client.stopRecording()
        await harness.transport.waitForRequestCount(1)

        try await client.reset()
        await harness.transport.resumeResponses()
        transcriber.finish(with: "Must not resurrect")

        let remaining = try await client.listNotes(filter: .all)
        let cancellationCount = await harness.transport.cancellationCount
        XCTAssertNotNil(projection)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertGreaterThanOrEqual(cancellationCount, 1)
    }

    func testEventsRemainMonotonicAndPublishStoppedNoteOnlyAfterBothStepsComplete() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client: any WhimClient = harness.makeService()
        let stream = client.events()
        _ = try await client.startRecording(source: .iphone)
        _ = try await client.stopRecording()
        await harness.transport.waitForRequestCount(1)
        _ = try await waitForNote(client: client, status: .sent)
        var iterator = stream.makeAsyncIterator()
        var events: [WhimEvent] = []
        while events.last?.note?.status != .sent, let event = await iterator.next() { events.append(event) }

        XCTAssertEqual(events.map(\.sequence), Array(1...events.count).map(UInt64.init))
        XCTAssertEqual(events.prefix(3).map(\.type), [.recordingStarted, .recordingStopped, .noteChanged])
        XCTAssertEqual(events.last?.note?.status, .sent)
    }
}

private func waitForNote(client: any WhimClient, status: DeliveryStatus) async throws -> NoteDetailProjection? {
    for _ in 0..<100 {
        if let note = try await client.listNotes(filter: .all).first,
           note.status == status { return try await client.note(id: note.id) }
        try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("Note never reached \(status.rawValue)")
    return nil
}

private func collectEvents(_ stream: AsyncStream<WhimEvent>, until kind: WhimEvent.Kind) async -> [WhimEvent] {
    let result = Task { () -> [WhimEvent] in
        var values: [WhimEvent] = []
        for await event in stream {
            values.append(event)
            if event.type == kind { return values }
        }
        return values
    }
    let timeout = Task {
        try? await Task.sleep(for: .seconds(1))
        result.cancel()
    }
    let values = await result.value
    timeout.cancel()
    return values
}

/// Fakes only the WCSession boundary; reason selection remains covered by its domain tests.
private final class SettingsConnectivitySession: WatchConnectivitySession, @unchecked Sendable {
    private let lock = NSLock()
    private var state: (available: Bool, activated: Bool, reason: PeerUnavailabilityReason?) = (false, false, nil)
    private var details: PeerConnectionDetails?
    var isAvailable: Bool { lock.withLock { state.available } }
    var isActivated: Bool { lock.withLock { state.activated } }
    var unavailabilityReason: PeerUnavailabilityReason? { lock.withLock { state.reason } }
    var isReachable: Bool { false }
    var connectionDetails: PeerConnectionDetails? { lock.withLock { details } }
    let outstandingUserInfo: [Data] = []
    let outstandingFileMetadata: [Data] = []
    func set(available: Bool, activated: Bool, reason: PeerUnavailabilityReason?, details: PeerConnectionDetails? = nil) {
        lock.withLock { state = (available, activated, reason); self.details = details }
    }
    func activate(receive: @escaping @Sendable (ConnectivitySessionEvent) -> Void) {}
    func transferUserInfo(_ data: Data) throws {}
    func sendMessage(_ data: Data) {}
    func transferFile(_ url: URL, metadata: Data) throws {}
    func updateApplicationContext(_ data: Data, credentials: Data?) throws {}
}

private final class WhimFacadeHarness: @unchecked Sendable {
    let root: URL
    let store: SQLiteWhimStore
    let files: AudioFileStore
    let recorder = FacadeRecorder()
    let credentials = FacadeCredentials()
    let transport: FacadeTransport
    let scheduler = FacadeScheduler()
    let clock: FacadeClock
    let preferences = FacadePreferences()
    let configuration: WebhookConfigurationService

    var databaseURL: URL { root.appendingPathComponent("whim.sqlite") }

    init(responses: [HTTPResponse] = [HTTPResponse(statusCode: 204)]) throws {
        let clock = FacadeClock(Date(timeIntervalSince1970: 1_000))
        self.clock = clock
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try SQLiteWhimStore.open(at: root.appendingPathComponent("whim.sqlite"), now: { clock.now })
        files = try AudioFileStore(root: root.appendingPathComponent("Audio"), closeWriter: { _ in })
        transport = FacadeTransport(responses: responses)
        configuration = WebhookConfigurationService(store: store, credentials: credentials)
    }

    func makeService(transcriber: any Transcriber = EmptyFacadeTranscriber(),
                     isConnected: @escaping @Sendable () async -> Bool = { true },
                     playback: any PlaybackAdapter = SystemPlaybackAdapter(),
                     permissions: any PermissionAdapter = SystemPermissionAdapter(),
                     preferences: (any PreferenceStoring)? = nil,
                     store selectedStore: (any WhimStore)? = nil,
                     requestBuilder: WebhookRequestBuilder = WebhookRequestBuilder(),
                     peer: ConnectivityMergeService? = nil,
                     mediaFiles: (any AudioFileManaging)? = nil,
                     waveform: any AudioWaveformAdapter = AVAudioWaveformAdapter(),
                     recoveryFiles: (any AudioFileManaging)? = nil,
                     recorder selectedRecorder: (any AudioRecorder)? = nil,
                     background: any BackgroundScheduling = NoBackgroundScheduler(),
                     notifications: any DeliveryNotificationAdapter = FacadeNotifications()) -> WhimService {
        let selectedStore = selectedStore ?? store
        let title = TitleService(transcriber: transcriber, store: selectedStore)
        let delivery = DeliveryService(store: selectedStore, credentials: credentials, transport: transport,
            notifications: notifications, clock: clock, scheduler: scheduler, isConnected: isConnected,
            requestBuilder: requestBuilder,
            titleSnapshot: { await title.enrich($0) }, scheduledFailure: { _, _ in },
            appVersion: "1.0.0", appBuild: "1")
        let recording = RecordingService(recorder: selectedRecorder ?? recorder, store: selectedStore, files: files)
        let configurationTest = ConfigurationTestService(credentials: credentials, transport: transport,
            fixtureAudioURL: root.appendingPathComponent("test.m4a"), appVersion: "1.0.0", appBuild: "1")
        return WhimService(recording: recording, store: selectedStore, files: mediaFiles ?? files, title: title,
            delivery: delivery, configuration: configuration, configurationTest: configurationTest,
            recovery: RecoveryScanner(store: selectedStore, files: recoveryFiles ?? files), preferences: preferences ?? self.preferences,
            credentials: credentials, scheduler: scheduler, permissions: permissions, playback: playback, peer: peer, waveform: waveform, clock: clock,
            background: background)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

private actor DeniedFacadePermissions: PermissionAdapter {
    private(set) var requests = 0
    func status(_ kind: PermissionKind) -> PermissionStatus { .denied }
    func request(_ kind: PermissionKind) -> PermissionStatus { requests += 1; return .denied }
    func openSettings() {}
}

private actor FacadeConnectivity {
    private(set) var value = false
    private var readOccurred = false
    private var readers: [CheckedContinuation<Void, Never>] = []
    func read() -> Bool {
        readOccurred = true
        readers.forEach { $0.resume() }; readers.removeAll()
        return value
    }
    func waitUntilRead() async {
        if readOccurred { return }
        await withCheckedContinuation { readers.append($0) }
    }
    func connect() { value = true }
}

private actor FacadePlayback: PlaybackAdapter {
    private var value: PlaybackProjection?
    func play(noteID: NoteID, url: URL) -> PlaybackProjection {
        let next = PlaybackProjection(noteID: noteID, isPlaying: true, elapsedSeconds: 0, durationSeconds: 2)
        value = next; return next
    }
    func stop() { value = nil }
    func snapshot() -> PlaybackProjection? { value }
}

private actor CountingPersistableWaveform: AudioWaveformAdapter {
    nonisolated let persistenceVersion: String? = "test-peaks-v1"
    private let peak: Float
    private(set) var decodeCount = 0

    init(peak: Float) { self.peak = peak }

    func waveform(at url: URL) -> [Float] {
        decodeCount += 1
        return Array(repeating: peak, count: 64)
    }
}

final class CountingAudioValidationFiles: AudioFileManaging {
    let base: AudioFileStore
    private let validations = Mutex(0)
    private let validationURL: URL?
    private let beforeValidation: @Sendable () -> Void
    init(base: AudioFileStore, validationURL: URL? = nil, beforeValidation: @escaping @Sendable () -> Void = {}) {
        self.base = base
        self.validationURL = validationURL
        self.beforeValidation = beforeValidation
    }
    var validationCount: Int { validations.withLock { $0 } }
    func audioError(at url: URL) -> LocalAudioError? {
        validations.withLock { $0 += 1 }
        if validationURL == nil || validationURL == url { beforeValidation() }
        return base.audioError(at: url)
    }
    func claimOwnership(noteID: NoteID) throws -> AudioFileOwnership? { try base.claimOwnership(noteID: noteID) }
    func deleteTemporary(sessionID: RecordingSessionID) throws { try base.deleteTemporary(sessionID: sessionID) }
    func durableNoteIDs() throws -> [NoteID] { try base.durableNoteIDs() }
    func durableAudio(noteID: NoteID) throws -> FinalizedAudio? { try base.durableAudio(noteID: noteID) }
    func audioURL(for noteID: NoteID) -> URL { base.audioURL(for: noteID) }
    func temporaryURL(for sessionID: RecordingSessionID) throws -> URL { try base.temporaryURL(for: sessionID) }
    func finalize(sessionID: RecordingSessionID, noteID: NoteID) throws -> FinalizedAudio {
        try base.finalize(sessionID: sessionID, noteID: noteID)
    }
    func makeDeliveredProtectionStrict(noteID: NoteID) throws { try base.makeDeliveredProtectionStrict(noteID: noteID) }
    func delete(noteID: NoteID) throws { try base.delete(noteID: noteID) }
    func playablePartial(sessionID: RecordingSessionID) throws -> PartialAudio? { try base.playablePartial(sessionID: sessionID) }
}

private actor FacadeRecorder: AudioRecorder {
    private let pair = AsyncStream.makeStream(of: RecordingEvent.self)
    private(set) var startCount = 0
    func events() -> AsyncStream<RecordingEvent> { pair.stream }
    func start(at url: URL) throws { startCount += 1; try writeAudioFixture(to: url) }
    func stop() { pair.continuation.yield(.encoderCompleted(duration: 1, peakPowerDBFS: -10)) }
    func discard() {}
    func emit(_ event: RecordingEvent) { pair.continuation.yield(event) }
}

private struct EmptyFacadeTranscriber: Transcriber {
    func transcribe(audioAt url: URL, locale: Locale) async throws -> String { "" }
}

private final class BlockingFacadeTranscriber: Transcriber, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    private var terminal: Result<String, Error>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var calls = 0
    var callCount: Int { lock.withLock { calls } }
    func transcribe(audioAt url: URL, locale: Locale) async throws -> String {
        lock.withLock { calls += 1; waiters.forEach { $0.resume() }; waiters.removeAll() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let terminal = lock.withLock { () -> Result<String, Error>? in
                    if let terminal { return terminal }
                    self.continuation = continuation
                    return nil
                }
                if let terminal { continuation.resume(with: terminal) }
            }
        } onCancel: {
            self.resolve(.failure(CancellationError()))
        }
    }
    func waitUntilStarted() async {
        await withCheckedContinuation { waiter in
            let alreadyStarted = lock.withLock { () -> Bool in
                guard calls == 0 else { return true }
                waiters.append(waiter)
                return false
            }
            if alreadyStarted { waiter.resume() }
        }
    }
    func finish(with value: String) { resolve(.success(value)) }
    private func resolve(_ value: Result<String, Error>) {
        let continuation = lock.withLock { () -> CheckedContinuation<String, Error>? in
            guard terminal == nil else { return nil }
            terminal = value
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume(with: value)
    }
}

private actor FacadeCredentials: CredentialStore {
    private var values: [ConfigurationRevisionID: StoredWebhookCredentials] = [:]
    private var suspendedRead: XCTestExpectation?
    private var readWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var readCount = 0
    func save(_ credentials: StoredWebhookCredentials, for revisionID: ConfigurationRevisionID) { values[revisionID] = credentials }
    func credentials(for revisionID: ConfigurationRevisionID) async -> StoredWebhookCredentials? {
        readCount += 1
        if let suspendedRead {
            await withCheckedContinuation { continuation in
                if readWaiters.isEmpty { suspendedRead.fulfill() }
                readWaiters.append(continuation)
            }
        }
        return values[revisionID]
    }
    func suspendReads(entered: XCTestExpectation) { suspendedRead = entered }
    func resumeReads() {
        suspendedRead = nil
        for waiter in readWaiters { waiter.resume() }
        readWaiters.removeAll()
    }
    func remove(for revisionID: ConfigurationRevisionID) { values[revisionID] = nil }
    func removeAll() { values.removeAll() }
    var count: Int { values.count }
}

private actor FacadeTransport: HTTPTransport {
    private(set) var requestCount = 0
    private(set) var cancellationCount = 0
    private var responses: [HTTPResponse]
    private var suspended = false
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    init(responses: [HTTPResponse]) { self.responses = responses }
    func send(_ request: WebhookRequest) async throws -> HTTPResponse {
        requestCount += 1
        let ready = waiters.filter { requestCount >= $0.0 }
        waiters.removeAll { requestCount >= $0.0 }
        ready.forEach { $0.1.resume() }
        while suspended {
            do { try await Task.sleep(for: .milliseconds(5)) }
            catch { cancellationCount += 1; throw error }
        }
        return responses.isEmpty ? HTTPResponse(statusCode: 204) : responses.removeFirst()
    }
    func waitForRequestCount(_ count: Int) async {
        if requestCount >= count { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }
    func suspendResponses() { suspended = true }
    func resumeResponses() { suspended = false }
}

private actor FacadeScheduler: DeliveryScheduler {
    private typealias Operation = @Sendable () async throws -> Void
    private var operations: [Operation] = []
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    func schedule(noteID: NoteID, earliest: Date,
        operation: @escaping @Sendable () async throws -> Void,
        onFailure: @escaping @Sendable (any Error) async -> Void) {
        operations.append(operation)
        let ready = waiters.filter { operations.count >= $0.0 }
        waiters.removeAll { operations.count >= $0.0 }
        ready.forEach { $0.1.resume() }
    }
    func cancel(noteID: NoteID) { operations.removeAll() }
    func waitForCount(_ count: Int) async {
        if operations.count >= count { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }
    func runNext() async throws { try await operations.removeFirst()() }
}

private final class FacadeClock: Clock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.withLock { value } }
    func advance(by interval: TimeInterval) { lock.withLock { value.addTimeInterval(interval) } }
}

private final class FacadeEventProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [DeliveryStatus] = []
    private var workflowErrors: [DeliveryWorkflowError] = []
    private var errorWaiters: [(DeliveryWorkflowError, CheckedContinuation<Void, Never>)] = []
    private var task: Task<Void, Never>?

    init(stream: AsyncStream<WhimEvent>) {
        task = Task { [weak self] in
            for await event in stream {
                guard let note = event.note else { continue }
                self?.record(status: note.status, workflowError: note.workflowError)
            }
        }
    }

    deinit { task?.cancel() }

    func waitForStatus(_ status: DeliveryStatus, count: Int,
                       file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<1_000 {
            if lock.withLock({ statuses.count(where: { $0 == status }) >= count }) { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Did not observe \(count) \(status) events", file: file, line: line)
    }

    func waitForWorkflowError(_ error: DeliveryWorkflowError) async {
        await withCheckedContinuation { continuation in
            let alreadyObserved = lock.withLock { () -> Bool in
                guard !workflowErrors.contains(error) else { return true }
                errorWaiters.append((error, continuation))
                return false
            }
            if alreadyObserved { continuation.resume() }
        }
    }

    private func record(status: DeliveryStatus, workflowError: DeliveryWorkflowError?) {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            statuses.append(status)
            if let workflowError { workflowErrors.append(workflowError) }
            let readyErrors = errorWaiters.filter { workflowErrors.contains($0.0) }
            errorWaiters.removeAll { workflowErrors.contains($0.0) }
            return readyErrors.map(\.1)
        }
        ready.forEach { $0.resume() }
    }
}

private struct FacadeNotifications: DeliveryNotificationAdapter {
    func notifyFailure(title: String, reason: String, noteID: NoteID) async {}
}

private actor FacadePreferences: PreferenceStoring {
    private var value = PreferenceInput.default
    func load() -> PreferenceInput { value }
    func save(_ input: PreferenceInput) { value = input }
    func reset() { value = .default }
}

private actor BlockingFacadePreferences: PreferenceStoring {
    private var saveContinuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func load() -> PreferenceInput { .default }
    func save(_ input: PreferenceInput) async {
        waiters.forEach { $0.resume() }; waiters.removeAll()
        await withCheckedContinuation { saveContinuation = $0 }
    }
    func reset() {}
    func waitUntilSaving() async {
        if saveContinuation != nil { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func finishSaving() { saveContinuation?.resume(); saveContinuation = nil }
}

final class CrossDeviceRaceTests: XCTestCase {
    func testInitiallyUnreadableWatchAudioSurvivesImmediateRetentionAndMetadataAcknowledgement() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        try await h.preferences.save(.init(retentionPolicy: .immediately,
            transcriptionEnabled: false, transcriptionLocaleIdentifier: nil))
        let transport = RetentionPeerTransport(); transport.connect()
        let merge = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .appleWatch, transport: transport)
        let id = NoteID()
        let source = h.files.audioURL(for: id)
        try Data("unreadable Watch audio".utf8).write(to: source)
        _ = try await h.store.saveFinalized(.init(id: id, recordingSessionID: RecordingSessionID(),
            title: "Preserve until accepted", titleSource: .timestamp, createdAt: h.clock.now, duration: 1,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false, audioURL: source))
        _ = try await h.store.apply(.receipt(.init(attemptID: AttemptID(), noteID: id,
            receivedAt: h.clock.now, statusCode: 204)), to: id)
        try await merge.queueNote(id)
        let unavailable = try XCTUnwrap(transport.states.first { if case .audioUnavailable = $0.payload { true } else { false } })
        let client = h.makeService(peer: merge)
        try await client.receivePeer(.message(.init(payload: .acknowledgement(.durable(unavailable.messageID)))))
        try await client.maintain()
        XCTAssertEqual(h.files.audioError(at: source), .unreadable, "Retention preserves the source even when it cannot currently be read")
        let pending = try await merge.pendingAudioNoteIDs()
        XCTAssertEqual(pending, [id])
        let note = try await h.store.note(id: id)
        XCTAssertNil(note?.audioExpiredAt)
    }

    func testDeletingNotePublishesAndAllowsRecordingWhileWatchSyncWaits() async throws {
        let harness = try WhimFacadeHarness(); defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let credentials = FacadeCredentials()
        let transport = RetentionPeerTransport()
        let peer = try ConnectivityMergeService(store: harness.store, files: harness.files, databaseURL: harness.databaseURL,
            root: harness.root.appendingPathComponent("Peer"), device: .iphone, credentials: credentials, transport: transport)
        let client = harness.makeService(peer: peer)
        try await client.launch()
        let id = NoteID()
        let audio = harness.files.audioURL(for: id)
        try writeAudioFixture(to: audio)
        _ = try await harness.store.saveFinalized(.init(id: id, recordingSessionID: .init(), title: "Note",
            titleSource: .timestamp, createdAt: harness.clock.now, duration: 2, source: .iphone,
            captureOutcome: .completed, requiresReview: false, audioURL: audio))

        let deleted = expectation(description: "The locally deleted Note disappears from History")
        let events = client.events()
        let observer = Task {
            for await event in events where event.type == .noteDeleted && event.noteID == id.rawValue.uuidString.lowercased() {
                deleted.fulfill()
                break
            }
        }
        defer { observer.cancel() }
        let blocked = expectation(description: "Watch sync waits on configuration lookup")
        await credentials.suspendReads(entered: blocked)
        transport.connect()
        let finished = expectation(description: "Delete returns before Watch sync completes")
        let deletion = Task {
            try await client.delete(noteID: id)
            finished.fulfill()
        }
        await fulfillment(of: [blocked], timeout: 2)

        let started = expectation(description: "Record starts while Watch sync is still suspended")
        let record = Task {
            _ = try await client.startRecording(source: .iphone)
            started.fulfill()
        }
        await fulfillment(of: [deleted, finished, started], timeout: 2)
        let saved = try await harness.store.note(id: id)
        XCTAssertNil(saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertTrue(transport.states.contains { $0.payload == .deletion(id) })
        await credentials.resumeReads()
        try await deletion.value
        try await record.value
        try await client.discardRecording()
    }

    func testBulkRetryIncludesFailedWatchAudioAndSkipsUnrelatedDeliveredHistory() async throws {
        let harness = try WhimFacadeHarness(); defer { harness.remove() }
        let peer = try ConnectivityMergeService(store: harness.store, files: harness.files, databaseURL: harness.databaseURL,
            root: harness.root.appendingPathComponent("Peer"), device: .iphone)
        let client = harness.makeService(peer: peer)
        try await client.launch()
        let archive = NoteID(), watch = NoteID()
        for id in [archive, watch] {
            _ = try await harness.store.saveFinalized(.init(id: id, recordingSessionID: .init(), title: "Note",
                titleSource: .timestamp, createdAt: harness.clock.now, duration: 2,
                source: id == watch ? .appleWatch : .iphone, captureOutcome: .completed, requiresReview: false,
                audioURL: harness.files.audioURL(for: id)))
            _ = try await harness.store.apply(.receipt(.init(attemptID: .init(), noteID: id,
                receivedAt: harness.clock.now, statusCode: 204)), to: id)
        }
        try await harness.store.setAudioSynchronization(.init(status: .failed, transferCount: 3), noteID: watch)
        try await DatabaseQueue(path: harness.databaseURL.path).write { db in
            try db.execute(sql: "UPDATE notes SET metadata = ? WHERE id = ?",
                arguments: [Data([0]), archive.rawValue.uuidString])
        }

        let count = try await client.retryAllFailed()
        XCTAssertEqual(count, 1)
        let retry = try await harness.store.note(id: watch)
        XCTAssertEqual(retry?.audioSynchronization?.status, .retrying)
        XCTAssertEqual(retry?.delivery.status, .sent)
        let requests = await harness.transport.requestCount
        XCTAssertEqual(requests, 0)
    }

    func testWatchAudioRetryPublishesAndAllowsRecordingWhileSyncWaits() async throws {
        let harness = try WhimFacadeHarness(); defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let credentials = FacadeCredentials()
        let transport = RetentionPeerTransport()
        let peer = try ConnectivityMergeService(store: harness.store, files: harness.files, databaseURL: harness.databaseURL,
            root: harness.root.appendingPathComponent("Peer"), device: .iphone, credentials: credentials, transport: transport)
        let client = harness.makeService(peer: peer)
        let id = NoteID()
        try await client.receivePeer(.message(.init(payload: .noteMetadata(.init(id: id, recordingSessionID: .init(),
            title: "Waiting on Watch", titleSource: .timestamp, createdAt: harness.clock.now, duration: 2,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false)))))
        try await harness.store.setAudioSynchronization(.init(status: .failed, transferCount: 3), noteID: id)

        let published = expectation(description: "The locally staged retry is published")
        let events = client.events()
        let observer = Task {
            for await event in events where event.note?.id == id && event.note?.audioSynchronization?.status == .retrying {
                published.fulfill()
                break
            }
        }
        defer { observer.cancel() }
        let blocked = expectation(description: "Watch sync waits on configuration lookup")
        await credentials.suspendReads(entered: blocked)
        transport.connect()
        let finished = expectation(description: "Retry returns while Watch sync is still suspended")
        let retry = Task {
            try await client.retry(noteID: id)
            finished.fulfill()
        }
        await fulfillment(of: [blocked], timeout: 2)

        let started = expectation(description: "Record starts while Watch sync is still suspended")
        let record = Task {
            _ = try await client.startRecording(source: .iphone)
            started.fulfill()
        }
        await fulfillment(of: [published, finished, started], timeout: 2)
        let saved = try await harness.store.note(id: id)
        XCTAssertNotNil(saved?.audioSynchronization?.requestID)
        XCTAssertTrue(transport.states.contains { envelope in
            guard case .audioRequest(let request) = envelope.payload else { return false }
            return request.noteID == id && request.requestID == saved?.audioSynchronization?.requestID
        })
        await credentials.resumeReads()
        try await retry.value
        try await record.value
        try await client.discardRecording()
    }

    func testPendingWatchNoteCanRetrySynchronizationAndBeDeletedWithoutDeliveryOrResurrection() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        _ = try await h.configuration.save(.init(endpoint: "https://example.com/receive"))
        let merge = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone)
        let client = h.makeService(peer: merge)
        let id = NoteID()
        let metadata = ConnectivityEnvelope(payload: .noteMetadata(.init(id: id, recordingSessionID: RecordingSessionID(),
            title: "Waiting on Watch", titleSource: .timestamp, createdAt: h.clock.now, duration: 1,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false)))
        try await client.receivePeer(.message(metadata))
        try await h.store.setAudioSynchronization(.init(status: .failed, transferCount: 3), noteID: id)

        let failed = try await client.listNotes(filter: .failed)
        XCTAssertEqual(failed.map(\.id), [id])
        try await client.retry(noteID: id)
        let retrying = try await client.listNotes(filter: .all).first
        XCTAssertEqual(retrying?.audioSynchronization?.status, .retrying)
        XCTAssertEqual(retrying?.audioSynchronization?.transferCount, 1)
        let requests = await h.transport.requestCount
        XCTAssertEqual(requests, 0, "Sync retry must never attempt Delivery with absent audio")

        try await client.delete(noteID: id)
        let fixture = Bundle.module.url(forResource: "configuration-test-fixture", withExtension: "m4a", subdirectory: "Fixtures")!
        try await client.receivePeer(.file(fixture, metadata))
        try await client.receivePeer(.message(metadata))
        let remaining = try await client.listNotes(filter: .all)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testRetentionPreservesPendingWatchHandoffUntilDurableAcknowledgement() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        let transport = RetentionPeerTransport()
        let merge = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .appleWatch, credentials: h.credentials, transport: transport)
        let client = h.makeService(peer: merge)
        try await client.updatePreferences(.init(retentionPolicy: .immediately,
            transcriptionEnabled: false, transcriptionLocaleIdentifier: nil))
        let session = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: h.clock.now, source: .appleWatch)
        try await h.store.saveRecordingSession(session)
        try writeAudioFixture(to: h.files.temporaryURL(for: session.id))
        let audio = try h.files.finalize(sessionID: session.id, noteID: session.noteID)
        _ = try await h.store.saveFinalized(.init(id: session.noteID, recordingSessionID: session.id,
            title: "Watch Note", titleSource: .timestamp, createdAt: session.createdAt, duration: 1,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false, audioURL: audio.url))
        _ = try await h.store.apply(.receipt(.init(attemptID: AttemptID(), noteID: session.noteID,
            receivedAt: h.clock.now, statusCode: 204)), to: session.noteID)
        try await merge.queueNote(session.noteID)
        try await client.maintain()
        XCTAssertTrue(FileManager.default.fileExists(atPath: audio.url.path), "Pending handoff must remain recoverable")
        transport.connect()
        try await merge.flush()
        let transfers = transport.files
        XCTAssertEqual(transfers.count, 1)
        for envelope in transfers {
            try await client.receivePeer(.message(.init(payload: .acknowledgement(.durable(envelope.messageID)))))
        }
        try await client.maintain()
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.url.path))
    }

    func testPeerReceiptPublishesAndReleasesCaptureBeforeSyncCompletes() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        _ = try await h.configuration.save(.init(endpoint: "https://example.com/whim"))
        let credentials = FacadeCredentials()
        let transport = RetentionPeerTransport()
        let peer = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: credentials, transport: transport)
        let client = h.makeService(peer: peer)
        try await client.launch()

        let id = NoteID()
        let audioURL = h.files.audioURL(for: id)
        try writeAudioFixture(to: audioURL)
        _ = try await h.store.saveFinalized(.init(id: id, recordingSessionID: .init(), title: "Watch Note",
            titleSource: .timestamp, createdAt: h.clock.now, duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false, audioURL: audioURL))
        let sent = expectation(description: "The merged Receipt is visible before peer transport completes")
        let events = client.events()
        let observer = Task {
            for await event in events where event.note?.id == id && event.note?.status == .sent {
                sent.fulfill()
                break
            }
        }
        defer { observer.cancel() }
        let blocked = expectation(description: "Peer flush is suspended at its configuration lookup")
        await credentials.suspendReads(entered: blocked)
        transport.connect()
        let receipt = Receipt(attemptID: .init(), noteID: id, receivedAt: h.clock.now, statusCode: 204)
        let receive = Task { try await client.receivePeer(.message(.init(payload: .receipt(receipt)))) }
        await fulfillment(of: [blocked], timeout: 2)

        let recording = expectation(description: "Capture starts while peer flush is suspended")
        let capture = Task {
            _ = try await client.startRecording(source: .iphone)
            recording.fulfill()
        }
        await fulfillment(of: [sent, recording], timeout: 2)
        await credentials.resumeReads()
        try await receive.value
        try await capture.value
        try await client.discardRecording()
    }

    func testPeerReceiptAppliesImmediateRetentionToExistingLocalAudio() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        let merge = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: h.credentials)
        let client = h.makeService(peer: merge)
        try await client.updatePreferences(.init(retentionPolicy: .immediately,
            transcriptionEnabled: false, transcriptionLocaleIdentifier: nil))
        let session = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: h.clock.now, source: .appleWatch)
        try await h.store.saveRecordingSession(session)
        try writeAudioFixture(to: h.files.temporaryURL(for: session.id))
        let audio = try h.files.finalize(sessionID: session.id, noteID: session.noteID)
        _ = try await h.store.saveFinalized(.init(id: session.noteID, recordingSessionID: session.id,
            title: "Watch Note", titleSource: .timestamp, createdAt: session.createdAt, duration: 1,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false, audioURL: audio.url))
        try await client.receivePeer(.message(.init(payload: .receipt(.init(attemptID: AttemptID(),
            noteID: session.noteID, receivedAt: h.clock.now, statusCode: 204)))))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.url.path))
        let history = try await client.listNotes(filter: .sent)
        XCTAssertEqual(history.first?.hasLocalAudio, false)
    }

    func testCaptureCanStartAndStopDuringIncomingWatchAudioValidation() async throws {
        let h = try WhimFacadeHarness()
        defer { h.remove() }
        let fixture = h.root.appendingPathComponent("incoming.m4a")
        try writeAudioFixture(to: fixture)
        let decoding = expectation(description: "The incoming Watch file is being decoded")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let files = CountingAudioValidationFiles(base: h.files, validationURL: fixture, beforeValidation: {
            decoding.fulfill()
            release.wait()
        })
        let peer = try ConnectivityMergeService(store: h.store, files: files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: h.credentials)
        let permissions = SuspendedOptionalPermissions()
        await permissions.release()
        let client = h.makeService(permissions: permissions, peer: peer)
        let id = NoteID()
        let metadata = ConnectivityEnvelope(payload: .noteMetadata(.init(id: id, recordingSessionID: .init(),
            title: "Watch Note", titleSource: .timestamp, createdAt: h.clock.now, duration: 1,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false)))
        try await client.receivePeer(.message(metadata))
        let transfer = Task { try await client.receivePeer(.file(fixture, metadata)) }
        await fulfillment(of: [decoding], timeout: 2)

        let finished = expectation(description: "Record and Stop complete during transfer validation")
        let capture = Task {
            _ = try await client.startRecording(source: .iphone)
            let note = try await client.stopRecording()
            finished.fulfill()
            return note
        }
        await fulfillment(of: [finished], timeout: 1)
        release.signal()

        let captured = try await capture.value
        XCTAssertNotNil(captured)
        try await transfer.value
        let imported = try await client.note(id: id)
        XCTAssertEqual(imported?.hasLocalAudio, true)
    }

    func testImmediateRetentionWaitsForImportedWatchTitle() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        let merge = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: h.credentials)
        let client = h.makeService(transcriber: AudioReadingPeerTranscriber(), peer: merge)
        try await client.updatePreferences(.init(retentionPolicy: .immediately,
            transcriptionEnabled: true, transcriptionLocaleIdentifier: nil))
        let id = NoteID()
        let metadata = ConnectivityEnvelope(payload: .noteMetadata(.init(id: id, recordingSessionID: RecordingSessionID(),
            title: "Watch timestamp", titleSource: .timestamp, createdAt: h.clock.now, duration: 1,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false)))
        try await client.receivePeer(.message(.init(payload: .receipt(.init(attemptID: AttemptID(), noteID: id,
            receivedAt: h.clock.now, statusCode: 204)))))
        try await client.receivePeer(.message(metadata))
        let fixture = Bundle.module.url(forResource: "configuration-test-fixture", withExtension: "m4a", subdirectory: "Fixtures")!
        try await client.receivePeer(.file(fixture, metadata))
        for _ in 0..<100 {
            let value = try await client.note(id: id)
            if value?.title == "An imported idea.", value?.hasLocalAudio == false { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let note = try await client.note(id: id)
        XCTAssertEqual(note?.title, "An imported idea.")
        XCTAssertEqual(note?.hasLocalAudio, false)
    }

    func testAlreadySentWatchImportStillGetsIPhoneTitleWithoutAnotherRequest() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        let merge = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: h.credentials)
        let client = h.makeService(transcriber: PeerTitleTranscriber(), playback: FacadePlayback(), peer: merge)
        let id = NoteID()
        let metadata = ConnectivityEnvelope(payload: .noteMetadata(.init(id: id, recordingSessionID: RecordingSessionID(),
            title: "Watch timestamp", titleSource: .timestamp, createdAt: h.clock.now, duration: 1,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false)))
        try await client.receivePeer(.message(.init(payload: .receipt(.init(attemptID: AttemptID(), noteID: id,
            receivedAt: h.clock.now, statusCode: 204)))))
        try await client.receivePeer(.message(metadata))
        let fixture = Bundle.module.url(forResource: "configuration-test-fixture", withExtension: "m4a", subdirectory: "Fixtures")!
        try await client.receivePeer(.file(fixture, metadata))
        for _ in 0..<100 {
            if try await client.note(id: id)?.title == "An imported idea." { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let note = try await client.note(id: id)
        XCTAssertEqual(note?.title, "An imported idea.")
        XCTAssertEqual(note?.status, .sent)
        let requests = await h.transport.requestCount
        XCTAssertEqual(requests, 0)
        _ = try await client.playNote(id)
        try await client.delete(noteID: id)
        let playing = await client.playbackSnapshot()
        let deleted = try await client.note(id: id)
        XCTAssertNil(playing, "Deleting an imported Note stops active system playback")
        XCTAssertNil(deleted)
        let files = FileManager.default.enumerator(at: h.root, includingPropertiesForKeys: nil)!
        XCTAssertFalse(files.allObjects.compactMap { $0 as? URL }.contains { $0.pathExtension == "m4a" },
            "Delete removes both imported audio and durable handoff copies")
    }

    func testDuplicatePeerResetDoesNotAnnounceErasureOfANewActiveCapture() async throws {
        let h = try WhimFacadeHarness(); defer { h.remove() }
        let merge = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: h.credentials)
        let notifications = FacadeNotificationProbe()
        let background = FacadeBackgroundScheduler()
        await background.replace(with: BackgroundWork(earliest: h.clock.now, requiresNetwork: true))
        let client = h.makeService(peer: merge, background: background, notifications: notifications)
        let reset = ConnectivityEnvelope(generation: .init(counter: 100, origin: UUID()), payload: .reset)
        try await client.receivePeer(.message(reset))
        let pending = await background.request
        let cancellations = await notifications.cancellations
        XCTAssertNil(pending)
        XCTAssertEqual(cancellations, 1)
        _ = try await client.startRecording(source: .iphone)
        let events = client.events()
        try await client.receivePeer(.message(reset))
        let received = await collectEvents(events, until: .settingsChanged)
        XCTAssertFalse(received.contains { $0.type == .notesReset })
        let active = try await client.activeRecording()
        XCTAssertNotNil(active)
        let repeatedCancellations = await notifications.cancellations
        XCTAssertEqual(repeatedCancellations, 1)
        try await client.discardRecording()
    }

    func testIPhoneImportsAndDeliversWhileWatchAttemptIsActiveOrFailedAtOlderEndpoint() async throws {
        for failed in [false, true] {
            let h = try WhimFacadeHarness(); defer { h.remove() }
            _ = try await h.configuration.save(.init(endpoint: "https://new.example.com/whim"))
            let merge = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.databaseURL,
                root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: h.credentials)
            let client = h.makeService(peer: merge)
            let id = NoteID()
            let metadata = ConnectivityEnvelope(payload: .noteMetadata(.init(id: id,
                recordingSessionID: RecordingSessionID(), title: "Watch recording", titleSource: .timestamp,
                createdAt: h.clock.now, duration: 1, source: .appleWatch, captureOutcome: .completed, requiresReview: false)))
            let watch = Attempt(noteID: id, configurationRevisionID: ConfigurationRevisionID(), device: .appleWatch,
                endpoint: .init(scheme: "https", host: "old.example.com", path: "/"), startedAt: h.clock.now)
            let state = ConnectivityEnvelope(payload: .attempt(failed
                ? .failed(.init(attempt: watch, failedAt: h.clock.now, reason: .httpStatus(400))) : .started(watch)))
            try await client.receivePeer(.message(state))
            try await client.receivePeer(.message(metadata))
            let fixture = Bundle.module.url(forResource: "configuration-test-fixture", withExtension: "m4a", subdirectory: "Fixtures")!
            try await client.receivePeer(.file(fixture, metadata))
            let delivered = try await waitForNote(client: client, status: .sent)
            XCTAssertEqual(delivered?.id, id.rawValue.uuidString.lowercased())
            let attempts = try await h.store.deliveryAttempts(noteID: id)
            XCTAssertEqual(Set(attempts.map(\.device)), Set([.appleWatch, .iphone]))
            XCTAssertEqual(Set(attempts.map(\.id)).count, 2)
            try await client.receivePeer(.message(.init(payload: .title(.init(noteID: id, title: "A late title", source: .transcription)))))
            let titled = try await client.note(id: id)
            XCTAssertEqual(titled?.title, "A late title")
            let requests = await h.transport.requestCount
            XCTAssertEqual(requests, 1, "Title arrival never creates another webhook request")
        }
    }
}

private struct PeerTitleTranscriber: Transcriber {
    func transcribe(audioAt url: URL, locale: Locale) async throws -> String { "An imported idea." }
}

private actor SuspendedOptionalPermissions: PermissionAdapter {
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    func status(_ kind: PermissionKind) async -> PermissionStatus {
        if kind == .notifications, !released {
            await withCheckedContinuation { continuation = $0; waiters.forEach { $0.resume() }; waiters = [] }
        }
        return .granted
    }
    func waitUntilBlocked() async {
        if continuation != nil { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { released = true; continuation?.resume(); continuation = nil }
    func request(_ kind: PermissionKind) async throws -> PermissionStatus { .granted }
    func openSettings() {}
}

private final class SuspendedRecoveryFiles: AudioFileManaging, @unchecked Sendable {
    let base: AudioFileStore
    let entered: XCTestExpectation
    private let condition = NSCondition()
    private var released = false
    let failFinalization: Bool
    let blockInventory: Bool
    init(base: AudioFileStore, entered: XCTestExpectation, failFinalization: Bool = false, blockInventory: Bool = false) {
        self.base = base; self.entered = entered; self.failFinalization = failFinalization; self.blockInventory = blockInventory
    }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
    func playablePartial(sessionID: RecordingSessionID) throws -> PartialAudio? {
        if !blockInventory { wait() }
        return try base.playablePartial(sessionID: sessionID)
    }
    private func wait() {
        condition.lock()
        entered.fulfill()
        while !released { condition.wait() }
        condition.unlock()
    }
    func claimOwnership(noteID: NoteID) throws -> AudioFileOwnership? { try base.claimOwnership(noteID: noteID) }
    func deleteTemporary(sessionID: RecordingSessionID) throws { try base.deleteTemporary(sessionID: sessionID) }
    func audioError(at url: URL) -> LocalAudioError? { base.audioError(at: url) }
    func durableNoteIDs() throws -> [NoteID] {
        if blockInventory { wait() }
        return try base.durableNoteIDs()
    }
    func durableAudio(noteID: NoteID) throws -> FinalizedAudio? { try base.durableAudio(noteID: noteID) }
    func audioURL(for id: NoteID) -> URL { base.audioURL(for: id) }
    func temporaryURL(for id: RecordingSessionID) throws -> URL { try base.temporaryURL(for: id) }
    func finalize(sessionID: RecordingSessionID, noteID: NoteID) throws -> FinalizedAudio {
        if failFinalization { throw POSIXError(.EIO) }
        return try base.finalize(sessionID: sessionID, noteID: noteID)
    }
    func makeDeliveredProtectionStrict(noteID: NoteID) throws { try base.makeDeliveredProtectionStrict(noteID: noteID) }
    func delete(noteID: NoteID) throws { try base.delete(noteID: noteID) }
}

private struct AudioReadingPeerTranscriber: Transcriber {
    func transcribe(audioAt url: URL, locale: Locale) async throws -> String {
        guard !(try Data(contentsOf: url)).isEmpty else { throw WhimServiceError.audioUnavailable }
        return "An imported idea."
    }
}

private final class RetentionPeerTransport: PeerTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var available = false
    private var transferred: [ConnectivityEnvelope] = []
    private var messages: [ConnectivityEnvelope] = []
    var isAvailable: Bool { lock.withLock { available } }
    var isActivated: Bool { true }
    var files: [ConnectivityEnvelope] { lock.withLock { transferred } }
    var states: [ConnectivityEnvelope] { lock.withLock { messages } }
    func connect() { lock.withLock { available = true } }
    func activate(receive: @escaping @Sendable (PeerEvent) -> Void) {}
    func transfer(_ envelope: ConnectivityEnvelope) throws { lock.withLock { messages.append(envelope) } }
    func transferFile(at url: URL, metadata: ConnectivityEnvelope) throws {
        _ = try Data(contentsOf: url)
        lock.withLock { transferred.append(metadata) }
    }
    func updateContext(_ envelope: ConnectivityEnvelope, credentials: StoredWebhookCredentials?) throws {}
}

private actor FacadeBackgroundScheduler: BackgroundScheduling {
    private(set) var request: BackgroundWork?
    func replace(with work: BackgroundWork?) { request = work }
}

private actor SuspendedBackgroundScheduler: BackgroundScheduling {
    private let entered: XCTestExpectation
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    init(entered: XCTestExpectation) { self.entered = entered }

    func replace(with work: BackgroundWork?) async {
        guard !released else { return }
        await withCheckedContinuation {
            continuation = $0
            entered.fulfill()
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor FacadeNotificationProbe: DeliveryNotificationAdapter {
    private(set) var cancellations = 0
    func notifyFailure(title: String, reason: String, noteID: NoteID) {}
    func cancelAll() { cancellations += 1 }
}

import XCTest
import Observation
import AVFoundation
import GRDB
@testable import WhimCore
@testable import WhimWatch

@MainActor
final class WatchModelIntegrationTests: XCTestCase {
    func testCaptureKeepsBoundedHistoryUntilPreviousNotesOpens() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let store = try SQLiteWhimStore.open(at: fixture.root.appendingPathComponent("whim.sqlite"))
        var savedIDs: [NoteID] = []
        for offset in 0..<40 {
            let id = NoteID()
            _ = try await store.saveFinalized(.init(id: id, recordingSessionID: RecordingSessionID(),
                title: "Note \(offset)", titleSource: .timestamp, createdAt: Date(timeIntervalSince1970: Double(100 + offset)),
                duration: 1, source: .appleWatch, captureOutcome: .completed, requiresReview: false,
                audioURL: fixture.root.appendingPathComponent("\(id.rawValue).m4a")))
            savedIDs.append(id)
        }
        let newestFirst = Array(savedIDs.reversed())
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()

        XCTAssertNotNil(model.recording)
        XCTAssertFalse(model.showsRecent)
        XCTAssertEqual(model.notes.map(\.id), Array(newestFirst.prefix(24)))

        await model.discard()
        model.showsRecent = true
        await waitForModel("Opening Previous Notes loads the older Notes") {
            model.notes.map(\.id) == newestFirst
        }

        model.showsRecent = false
        await model.activate(startOnLaunch: false)
        XCTAssertEqual(model.notes.map(\.id), Array(newestFirst.prefix(24)))
    }

    func testSilenceAutoStopReturnsToIdleWithOneStopHapticPerSession() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        var stops = 0
        let model = WatchModel(client: fixture.client, haptic: { if $0 == .stop { stops += 1 } })
        await model.activate()
        for tick in 0...2 { await fixture.microphone.emit(.meter(elapsed: Double(tick) / 10, peakPowerDBFS: -20)) }
        for tick in 3...33 { await fixture.microphone.emit(.meter(elapsed: Double(tick) / 10, peakPowerDBFS: -60)) }
        try await waitForNote(fixture.client)
        for _ in 0..<100 where model.recording != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.recording)
        XCTAssertEqual(stops, 1)
        await model.stop()
        XCTAssertEqual(stops, 1, "An idempotent Stop must not repeat feedback")
        await model.record()
        await model.stop()
        XCTAssertEqual(stops, 2, "Manual Stop also emits feedback only once")
    }

    func testRepeatedSystemRecordFocusesCaptureFromPreviousNotes() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        model.showsRecent = true
        _ = try await CaptureEntryService(client: fixture.client, source: .appleWatch).record()
        for _ in 0..<100 {
            if !model.showsRecent { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.showsRecent)
        await model.discard()
    }

    func testComplicationLaunchRestartsIdleCaptureAndPreservesExistingSession() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        await model.stop()
        await model.handleCaptureURL(URL(string: "whim://record")!)
        let first = try await fixture.client.activeRecording()
        XCTAssertNotNil(first)
        await model.handleCaptureURL(URL(string: "whim://record")!)
        let repeated = try await fixture.client.activeRecording()
        XCTAssertEqual(first, repeated)
        await model.discard()
        await model.handleCaptureURL(URL(string: "other://record")!)
        let ignored = try await fixture.client.activeRecording()
        XCTAssertNil(ignored)
    }

    func testLaunchRecordsBeforeOptionalSettingsComplete() async throws {
        let permissions = SlowWatchPermissions()
        let fixture = try WatchFixture(permissions: permissions)
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        let activation = Task { await model.activate() }
        await permissions.waitUntilBlocked()
        XCTAssertNotNil(model.recording, "Microphone capture must precede optional settings")
        await permissions.release()
        await activation.value
        await model.discard()
    }

    func testRecordingPowerEventsDriveTheLiveWaveformAndStopResetsIt() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()

        await fixture.microphone.emit(.peakPower(-18))
        for _ in 0..<100 {
            if model.peakPowerDBFS == -18 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.peakPowerDBFS, -18)

        await model.stop()
        XCTAssertEqual(model.peakPowerDBFS, -160)
    }

    func testMaximumDurationWarningResetsWhenSessionStopsAndNextSessionStarts() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()

        await fixture.microphone.emit(.elapsed(290))
        for _ in 0..<100 where !model.warned { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.warned)
        XCTAssertEqual(model.elapsed, 290)

        await model.stop()
        XCTAssertNil(model.recording)
        XCTAssertFalse(model.warned, "Stopping must clear the five-minute warning")
        XCTAssertEqual(model.elapsed, 0, "Stopping must reset elapsed display")

        _ = try await CaptureEntryService(client: fixture.client, source: .appleWatch).record()
        for _ in 0..<100 where model.recording == nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.recording)
        XCTAssertFalse(model.warned, "A new Recording Session must not inherit a prior warning")
        XCTAssertEqual(model.elapsed, 0, "A new Recording Session must start elapsed at zero")
        await model.discard()
    }

    func testMeasuredToneShapesTheWaveformAndResetsForTheNextSession() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        let samples = (0..<1600).map { Float(0.5 * sin(2 * .pi * 800 * Double($0) / 16000)) }
        let signal = RecordingSignal.measure(samples, sampleRate: 16000)
        await fixture.microphone.emit(.signal(signal))
        await fixture.microphone.emit(.elapsed(1))
        for _ in 0..<200 where model.elapsed != 1 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.peakPowerDBFS, Double(signal.peakPowerDBFS), accuracy: 0.01)
        XCTAssertEqual(model.recordingTone, Double(signal.tone), accuracy: 0.015)
        let heldTone = model.recordingTone
        await fixture.microphone.emit(.elapsed(20))
        for _ in 0..<200 where model.elapsed != 20 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.recordingTone, heldTone, "Elapsed time must not drive tone")
        await model.discard()
        XCTAssertEqual(model.recordingTone, 0)
        await model.record()
        XCTAssertEqual(model.recordingTone, 0)
        await model.discard()
    }

    func testLaunchAndWristDownRestoreOneRecordingSession() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        let initial = try await fixture.client.activeRecording()
        XCTAssertEqual(initial?.source, .appleWatch)
        await model.activate()
        let restored = try await fixture.client.activeRecording()
        XCTAssertEqual(restored?.sessionID, initial?.sessionID)
        await model.discard()
    }
    func testMissingPermissionCreatesNoRecordingSession() async throws {
        let fixture = try WatchFixture(permission: .denied)
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        let session = try await fixture.client.activeRecording()
        XCTAssertNil(session)
        let notes = try await fixture.client.listNotes(filter: .all)
        XCTAssertTrue(notes.isEmpty)
    }

    func testStopPreservesTimestampNoteAndDoesNotRestartOnReactivation() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        await model.stop()
        await model.activate()
        let notes = try await fixture.client.listNotes(filter: .all)
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes.first?.title, "Sep 4, 2026 at 10:00")
        XCTAssertEqual(notes.first?.status, .setupRequired)
        XCTAssertEqual(notes.first?.source, .appleWatch)
        let session = try await fixture.client.activeRecording()
        XCTAssertNil(session)
    }

    func testDiscardCreatesNoNoteAndExplicitRecordStartsAgain() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        await model.discard()
        let notes = try await fixture.client.listNotes(filter: .all)
        XCTAssertTrue(notes.isEmpty)
        await model.record()
        let session = try await fixture.client.activeRecording()
        XCTAssertNotNil(session)
        await model.discard()
    }

    func testInterruptedRecordingIsPreservedWithoutImplicitMicrophoneResume() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        await fixture.microphone.emit(.interruption)
        try await waitForNote(fixture.client)
        await model.activate()
        let session = try await fixture.client.activeRecording()
        XCTAssertNil(session)
        let notes = try await fixture.client.listNotes(filter: .all)
        XCTAssertEqual(notes.count, 1)
    }

    func testFiveMinuteLimitFinalizesOneNote() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        await fixture.microphone.emit(.elapsed(300))
        try await waitForNote(fixture.client)
        let session = try await fixture.client.activeRecording()
        XCTAssertNil(session)
        let notes = try await fixture.client.listNotes(filter: .all)
        XCTAssertEqual(notes.count, 1)
    }

    func testConfiguredOfflineWatchQueuesWithoutConsumingAnAttempt() async throws {
        let fixture = try WatchFixture()
        defer { fixture.remove() }
        _ = try await fixture.client.updateWebhook(.init(endpoint: "https://example.com/receive"))
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        await model.stop()
        let notes = try await fixture.client.listNotes(filter: .all)
        let note = try XCTUnwrap(notes.first)
        XCTAssertEqual(note.status, .queued)
        let detail = try await fixture.client.note(id: note.id)
        XCTAssertEqual(detail?.attempts.count, 0)
    }

    func testConfiguredOnlineWatchDeliversDirectlyWithWatchAttempt() async throws {
        let fixture = try WatchFixture(connected: true)
        defer { fixture.remove() }
        _ = try await fixture.client.updateWebhook(.init(endpoint: "https://example.com/receive"))
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        await model.stop()
        for _ in 0..<100 {
            if try await fixture.client.listNotes(filter: .sent).count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let notes = try await fixture.client.listNotes(filter: .sent)
        let note = try XCTUnwrap(notes.first)
        let detail = try await fixture.client.note(id: note.id)
        XCTAssertEqual(detail?.attempts.first?.device, .appleWatch)
    }

    func testPendingRetryCannotBlockStopOrSkipDeletion() async throws {
        for deleting in [false, true] {
            let fixture = try WatchFixture(connected: true)
            defer { fixture.remove() }
            await fixture.transport.setResponses([400, 204])
            _ = try await fixture.client.updateWebhook(.init(endpoint: "https://example.com/receive"))
            let model = WatchModel(client: fixture.client, haptic: { _ in })
            await model.activate()
            await model.stop()
            let old = try await failedNote(fixture.client)
            await model.record()
            await fixture.transport.suspend()
            let retry = Task { await model.retry(old) }
            try await fixture.transport.waitForRequests(2)
            let completed = expectation(description: "User command completes before retry response")
            let command = Task {
                if deleting { await model.delete(old) } else { await model.stop() }
                completed.fulfill()
            }
            await fulfillment(of: [completed], timeout: 1)
            await fixture.transport.resume()
            await retry.value
            await command.value
            if deleting {
                let remaining = try await fixture.client.note(id: old.id)
                XCTAssertNil(remaining, "Delete must execute while Retry is pending")
                await model.discard()
            } else {
                let active = try await fixture.client.activeRecording()
                XCTAssertNil(active, "Stop must not be dropped while Retry is pending")
            }
        }
    }

    func testDeliveryEventUpdatesRecentNoteWhileFullHistoryReadFails() async throws {
        let fixture = try WatchFixture(connected: true)
        defer { fixture.remove() }
        _ = try await fixture.client.updateWebhook(.init(endpoint: "https://example.com/receive"))
        await fixture.transport.suspend()
        let model = WatchModel(client: fixture.client, haptic: { _ in })
        await model.activate()
        await model.stop()
        try await fixture.transport.waitForRequests(1)
        await waitForModel("The pending Note is visible before its Receipt") {
            model.notes.first?.status == .sending
        }
        let noteID = try XCTUnwrap(model.notes.first?.id)
        var databaseConfiguration = Configuration()
        databaseConfiguration.busyMode = .timeout(5)
        let database = try DatabaseQueue(path: fixture.root.appendingPathComponent("whim.sqlite").path,
            configuration: databaseConfiguration)
        defer { try? database.close() }
        // Only full timeline reads use the sort column. Delivery can still persist and read this Note.
        try await database.write { try $0.execute(sql: "ALTER TABLE notes RENAME COLUMN created_at TO unavailable_created_at") }
        await fixture.transport.resume()
        await waitForModel("The Receipt updates the saved Note without a history read") {
            model.notes.count == 1 && model.notes.first?.id == noteID && model.notes.first?.status == .sent
        }
        XCTAssertNil(model.error)
        await model.refreshNotes()
        XCTAssertEqual(model.error, "Recent Notes could not be refreshed. Try again.")
        try await database.write { try $0.execute(sql: "ALTER TABLE notes RENAME COLUMN unavailable_created_at TO created_at") }
        _ = try await fixture.client.startRecording(source: .appleWatch)
        _ = try await fixture.client.stopRecording()
        await waitForModel("The later event restores both Notes and clears the error") {
            model.notes.count == 2 && model.error == nil
        }
        XCTAssertNil(model.error)
    }

    private func waitForModel(_ description: String, condition: @escaping @MainActor () -> Bool) async {
        let changed = expectation(description: description)
        let observation = WatchModelCondition(condition: condition, expectation: changed)
        observation.observe()
        await fulfillment(of: [changed], timeout: 5)
        withExtendedLifetime(observation) {}
    }

    private func failedNote(_ client: WhimService) async throws -> NoteProjection {
        for _ in 0..<100 {
            if let note = try await client.listNotes(filter: .failed).first { return note }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WhimServiceError.setupRequired("Fixture did not produce a failed Note")
    }

    private func waitForNote(_ client: WhimService) async throws {
        for _ in 0..<100 {
            if try await !client.listNotes(filter: .all).isEmpty { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Finalization did not produce a Note")
    }

}

@MainActor private final class WatchModelCondition {
    private let condition: @MainActor () -> Bool
    private let expectation: XCTestExpectation
    private var fulfilled = false

    init(condition: @escaping @MainActor () -> Bool, expectation: XCTestExpectation) {
        self.condition = condition
        self.expectation = expectation
    }

    func observe() {
        guard !fulfilled else { return }
        let matched = withObservationTracking {
            condition()
        } onChange: { [weak self] in
            // Observation reports willSet; inspect again on the actor after mutation.
            Task { @MainActor in self?.observe() }
        }
        if matched {
            fulfilled = true
            expectation.fulfill()
        }
    }
}

private final class WatchFixture {
    let root: URL
    let client: WhimService
    let microphone: WatchMicrophone
    let transport = WatchTransport()
    init(permission: PermissionStatus = .granted, connected: Bool = false, permissions: (any PermissionAdapter)? = nil) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = try SQLiteWhimStore.open(at: root.appendingPathComponent("whim.sqlite"))
        let files = try AudioFileStore(root: root.appendingPathComponent("Audio"), closeWriter: { _ in })
        microphone = WatchMicrophone()
        let recording = RecordingService(recorder: microphone, store: store, files: files,
            now: { Date(timeIntervalSince1970: 1_000) }, timestampTitle: { _ in "Sep 4, 2026 at 10:00" })
        let title = TitleService(transcriber: WatchNoTranscription(), store: store)
        let credentials = WatchCredentials()
        let scheduler = InProcessDeliveryScheduler()
        let delivery = DeliveryService(store: store, credentials: credentials, transport: transport,
            notifications: WatchNotifications(), scheduler: scheduler, isConnected: { connected },
            scheduledFailure: { _, _ in }, device: .appleWatch, appVersion: "1", appBuild: "1")
        client = WhimService(recording: recording, store: store, files: files, title: title,
            delivery: delivery, configuration: WebhookConfigurationService(store: store, credentials: credentials),
            configurationTest: ConfigurationTestService(credentials: credentials, transport: transport,
                fixtureAudioURL: root.appendingPathComponent("fixture.m4a"), appVersion: "1", appBuild: "1"),
            recovery: RecoveryScanner(store: store, files: files),
            preferences: try UserDefaultsPreferenceStore(suiteName: "watch-test-\(UUID())"),
            credentials: credentials, scheduler: scheduler, permissions: permissions ?? WatchPermissions(value: permission))
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}
private actor WatchMicrophone: AudioRecorder {
    let pair = AsyncStream.makeStream(of: RecordingEvent.self)
    func events() -> AsyncStream<RecordingEvent> { pair.stream }
    func start(at url: URL) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let writer = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
        ])
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000)!
        buffer.frameLength = 32_000
        buffer.floatChannelData![0].initialize(repeating: 0.1, count: 32_000)
        try writer.write(from: buffer)
    }
    func stop() { pair.continuation.yield(.encoderCompleted(duration: 2, peakPowerDBFS: -12)) }
    func discard() {}
    func emit(_ event: RecordingEvent) { pair.continuation.yield(event) }
}
private struct WatchNoTranscription: Transcriber {
    func transcribe(audioAt url: URL, locale: Locale) throws -> String { throw TranscriptionError.unavailable }
}
private actor WatchCredentials: CredentialStore {
    var values: [ConfigurationRevisionID: StoredWebhookCredentials] = [:]
    func save(_ credentials: StoredWebhookCredentials, for revisionID: ConfigurationRevisionID) { values[revisionID] = credentials }
    func credentials(for revisionID: ConfigurationRevisionID) -> StoredWebhookCredentials? { values[revisionID] }
    func remove(for revisionID: ConfigurationRevisionID) { values[revisionID] = nil }
    func removeAll() { values.removeAll() }
}
private actor WatchTransport: HTTPTransport {
    private var responses: [Int] = []
    private var suspended = false
    private var requests = 0
    func send(_ request: WebhookRequest) async throws -> HTTPResponse {
        requests += 1
        while suspended { try await Task.sleep(for: .milliseconds(5)) }
        return .init(statusCode: responses.isEmpty ? 204 : responses.removeFirst())
    }
    func setResponses(_ responses: [Int]) { self.responses = responses }
    func suspend() { suspended = true }
    func resume() { suspended = false }
    func waitForRequests(_ count: Int) async throws {
        for _ in 0..<200 {
            if requests >= count { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WhimServiceError.setupRequired("Fixture HTTP request did not start")
    }
}
private struct WatchNotifications: DeliveryNotificationAdapter {
    func notifyFailure(title: String, reason: String, noteID: NoteID) async {}
}
private struct WatchPermissions: PermissionAdapter {
    let value: PermissionStatus
    func status(_ kind: PermissionKind) async -> PermissionStatus { value }
    func request(_ kind: PermissionKind) async -> PermissionStatus { value }
    func openSettings() async {}
}

private actor SlowWatchPermissions: PermissionAdapter {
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

final class WatchAudioSessionIntegrationTests: XCTestCase {
    // Break: Without the HFP option watchOS hides Bluetooth microphones and records from the built-in one.
    func testWatchCaptureAllowsBluetoothMicrophones() throws {
        try WatchAudioSessionAdapter.configureSession()
        let session = AVAudioSession.sharedInstance()
        XCTAssertEqual(session.category, .record)
        XCTAssertTrue(session.categoryOptions.contains(.allowBluetoothHFP))
    }
}

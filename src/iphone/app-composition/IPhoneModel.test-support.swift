import AVFoundation
import Foundation
import XCTest
#if !WHIM_SYSTEM_SURFACE_TESTS
import GRDB
#endif
@testable import WhimCore

/// Real commands and persistence, with controlled delivery of the public event stream.
final class DeferredRecordingEventsClient: WhimClient, @unchecked Sendable {
    let base: WhimService
    private let stopped: XCTestExpectation?
    private let beforeStartReturns: @Sendable () async -> Void
    private let beforeNoteRead: @Sendable () async -> Void
    private let beforeHistoryRead: @Sendable () async -> Void
    private let beforePlayStarts: @Sendable (NoteID) async -> Void
    private let pair = AsyncStream.makeStream(of: WhimEvent.self)
    private let lock = NSLock()
    private var holding = false
    private var pending: [WhimEvent] = []
    private var detailReads = 0
    private var activeRecordingReads = 0
    private var historyReads = 0
    private var fullHistoryReads = 0
    private var observation: Task<Void, Never>?

    init(base: WhimService, stopped: XCTestExpectation? = nil, beforeNoteRead: @escaping @Sendable () async -> Void = {},
         beforePlayStarts: @escaping @Sendable (NoteID) async -> Void = { _ in },
         beforeStartReturns: @escaping @Sendable () async -> Void = {},
         beforeHistoryRead: @escaping @Sendable () async -> Void = {}) {
        self.base = base; self.stopped = stopped
        self.beforeStartReturns = beforeStartReturns
        self.beforeNoteRead = beforeNoteRead
        self.beforeHistoryRead = beforeHistoryRead
        self.beforePlayStarts = beforePlayStarts
        let stream = base.events()
        observation = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                self?.forward(event)
            }
        }
    }
    func cancel() { observation?.cancel(); pair.continuation.finish() }
    func holdEvents() { lock.withLock { holding = true } }
    func releaseEvents() -> Int {
        lock.withLock {
            let changes = pending.filter { $0.type != .recordingProgress }.count
            for event in pending { pair.continuation.yield(event) }
            pending.removeAll(); holding = false
            return changes
        }
    }
    private func forward(_ event: WhimEvent) {
        lock.withLock {
            if holding {
                pending.append(event)
                if event.type == .recordingStopped { stopped?.fulfill() }
            } else { pair.continuation.yield(event) }
        }
    }
    func events() -> AsyncStream<WhimEvent> { pair.stream }
    func emit(_ event: WhimEvent) { pair.continuation.yield(event) }
    func startup() async throws -> StartupProjection { try await base.startup() }
    func maintain() async throws { try await base.maintain() }
    func settings() async throws -> SettingsProjection { try await base.settings() }
    func startRecording(source: CaptureSource) async throws -> RecordingProjection {
        let value = try await base.startRecording(source: source)
        await beforeStartReturns()
        return value
    }
    var activeRecordingReadCount: Int { lock.withLock { activeRecordingReads } }
    func activeRecording() async throws -> RecordingProjection? {
        lock.withLock { activeRecordingReads += 1 }
        return try await base.activeRecording()
    }
    func stopRecording() async throws -> NoteProjection? { try await base.stopRecording() }
    func discardRecording() async throws { try await base.discardRecording() }
    var historyReadCount: Int { lock.withLock { historyReads } }
    var fullHistoryReadCount: Int { lock.withLock { fullHistoryReads } }
    func listNotes(filter: NoteFilter) async throws -> [NoteProjection] {
        lock.withLock { historyReads += 1; fullHistoryReads += 1 }
        await beforeHistoryRead()
        return try await base.listNotes(filter: filter)
    }
    func recentNotes(limit: Int) async throws -> [NoteProjection] {
        lock.withLock { historyReads += 1 }
        return try await base.recentNotes(limit: limit)
    }
    func waveform(noteID: NoteID) async throws -> AudioWaveform { try await base.waveform(noteID: noteID) }
    var noteDetailReadCount: Int { lock.withLock { detailReads } }
    func note(id: NoteID) async throws -> NoteDetailProjection? {
        lock.withLock { detailReads += 1 }
        await beforeNoteRead()
        return try await base.note(id: id)
    }
    func playNote(_ noteID: NoteID) async throws -> PlaybackProjection {
        await beforePlayStarts(noteID)
        return try await base.playNote(noteID)
    }
    func stopPlayback() async { await base.stopPlayback() }
    func playbackSnapshot() async -> PlaybackProjection? { await base.playbackSnapshot() }
    func retry(noteID: NoteID) async throws { try await base.retry(noteID: noteID) }
    func retryAllFailed() async throws -> Int { try await base.retryAllFailed() }
    func sendRecovered(noteID: NoteID) async throws { try await base.sendRecovered(noteID: noteID) }
    func delete(noteID: NoteID) async throws { try await base.delete(noteID: noteID) }
    func updateWebhook(_ input: WebhookConfigurationInput) async throws -> ConfigurationUpdateResult { try await base.updateWebhook(input) }
    func patchWebhook(_ patch: WebhookPatch) async throws -> ConfigurationUpdateResult { try await base.patchWebhook(patch) }
    func testWebhook() async throws -> ConfigurationTestResult { try await base.testWebhook() }
    func updatePreferences(_ input: PreferenceInput) async throws { try await base.updatePreferences(input) }
    func reset() async throws { try await base.reset() }
}

final class WhimFacadeHarness: @unchecked Sendable {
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

    init(responses: [HTTPResponse] = [HTTPResponse(statusCode: 204)], root existingRoot: URL? = nil) throws {
        let clock = FacadeClock(Date(timeIntervalSince1970: 1_000))
        self.clock = clock
        root = existingRoot ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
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
                     onboarding: any OnboardingStoring = TestOnboarding(),
                     waveform: any AudioWaveformAdapter = AVAudioWaveformAdapter(),
                     activity: (any RecordingActivityManaging)? = nil,
                     recoveryFiles: (any AudioFileManaging)? = nil) -> WhimService {
        let selectedStore = selectedStore ?? store
        let title = TitleService(transcriber: transcriber, store: selectedStore)
        let delivery = DeliveryService(store: selectedStore, credentials: credentials, transport: transport,
            notifications: FacadeNotifications(), clock: clock, scheduler: scheduler, isConnected: isConnected,
            requestBuilder: requestBuilder,
            titleSnapshot: { await title.enrich($0) }, scheduledFailure: { _, _ in },
            appVersion: "1.0.0", appBuild: "1")
        let recording = RecordingService(recorder: recorder, store: selectedStore, files: files, activity: activity)
        let configurationTest = ConfigurationTestService(credentials: credentials, transport: transport,
            fixtureAudioURL: root.appendingPathComponent("test.m4a"), appVersion: "1.0.0", appBuild: "1")
        return WhimService(recording: recording, store: selectedStore, files: files, title: title,
            delivery: delivery, configuration: configuration, configurationTest: configurationTest,
            recovery: RecoveryScanner(store: selectedStore, files: recoveryFiles ?? files), preferences: preferences ?? self.preferences,
            credentials: credentials, scheduler: scheduler, onboarding: onboarding, permissions: permissions, playback: playback, peer: peer, waveform: waveform)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

actor DeniedFacadePermissions: PermissionAdapter {
    private(set) var requests = 0
    func status(_ kind: PermissionKind) -> PermissionStatus { .denied }
    func request(_ kind: PermissionKind) -> PermissionStatus { requests += 1; return .denied }
    func openSettings() {}
}

actor FacadeConnectivity {
    private(set) var value = false
    var readOccurred = false
    var readers: [CheckedContinuation<Void, Never>] = []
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

actor FacadePlayback: PlaybackAdapter {
    var value: PlaybackProjection?
    func play(noteID: NoteID, url: URL) -> PlaybackProjection {
        let next = PlaybackProjection(noteID: noteID, isPlaying: true, elapsedSeconds: 0, durationSeconds: 2)
        value = next; return next
    }
    func stop() { value = nil }
    func snapshot() -> PlaybackProjection? { value }
}

actor FacadeRecorder: AudioRecorder {
    let pair = AsyncStream.makeStream(of: RecordingEvent.self)
    private(set) var startCount = 0
    private var preparedAudio: URL?
    func usePreparedAudio(at url: URL) { preparedAudio = url }
    func events() -> AsyncStream<RecordingEvent> { pair.stream }
    func start(at url: URL) throws {
        startCount += 1
        if let preparedAudio { try FileManager.default.copyItem(at: preparedAudio, to: url) }
        else { try writeAudioFixture(to: url) }
    }
    private(set) var usesSession = false
    private var playsEndSound = false
    private var stopFails = false
    func failStop() { stopFails = true }
    func playEndSound() { playsEndSound = true }
    func stop() {
        usesSession = playsEndSound
        pair.continuation.yield(stopFails ? .failure : .encoderCompleted(duration: 1, peakPowerDBFS: -10))
    }
    func discard() {}
    /// Like an end sound, which outlasts the recording by a moment.
    func waitUntilSessionIsReleased() async {
        guard usesSession else { return }
        try? await Task.sleep(for: .milliseconds(100))
        usesSession = false
    }
    func emit(_ event: RecordingEvent) { pair.continuation.yield(event) }
}

struct EmptyFacadeTranscriber: Transcriber {
    func transcribe(audioAt url: URL, locale: Locale) async throws -> String { "" }
}

final class BlockingFacadeTranscriber: Transcriber, @unchecked Sendable {
    let lock = NSLock()
    var continuation: CheckedContinuation<String, Error>?
    var terminal: Result<String, Error>?
    var waiters: [CheckedContinuation<Void, Never>] = []
    var calls = 0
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
    func resolve(_ value: Result<String, Error>) {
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

actor FacadeCredentials: CredentialStore {
    var values: [ConfigurationRevisionID: StoredWebhookCredentials] = [:]
    func save(_ credentials: StoredWebhookCredentials, for revisionID: ConfigurationRevisionID) { values[revisionID] = credentials }
    func credentials(for revisionID: ConfigurationRevisionID) -> StoredWebhookCredentials? { values[revisionID] }
    func remove(for revisionID: ConfigurationRevisionID) { values[revisionID] = nil }
    func removeAll() { values.removeAll() }
    var count: Int { values.count }
}

actor FacadeTransport: HTTPTransport {
    private(set) var requestCount = 0
    private(set) var cancellationCount = 0
    var responses: [HTTPResponse]
    var suspended = false
    var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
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

actor FacadeScheduler: DeliveryScheduler {
    typealias Operation = @Sendable () async throws -> Void
    var operations: [Operation] = []
    var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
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

final class FacadeClock: Clock, @unchecked Sendable {
    let lock = NSLock()
    var value: Date
    init(_ value: Date) { self.value = value }
    var now: Date { lock.withLock { value } }
    func advance(by interval: TimeInterval) { lock.withLock { value.addTimeInterval(interval) } }
}

final class FacadeEventProbe: @unchecked Sendable {
    let lock = NSLock()
    var statuses: [DeliveryStatus] = []
    var workflowErrors: [DeliveryWorkflowError] = []
    var statusWaiters: [(DeliveryStatus, Int, CheckedContinuation<Void, Never>)] = []
    var errorWaiters: [(DeliveryWorkflowError, CheckedContinuation<Void, Never>)] = []
    var task: Task<Void, Never>?

    init(stream: AsyncStream<WhimEvent>) {
        task = Task { [weak self] in
            for await event in stream {
                guard let note = event.note else { continue }
                self?.record(status: note.status, workflowError: note.workflowError)
            }
        }
    }

    deinit { task?.cancel() }

    func waitForStatus(_ status: DeliveryStatus, count: Int) async {
        await withCheckedContinuation { continuation in
            let alreadyObserved = lock.withLock { () -> Bool in
                guard statuses.count(where: { $0 == status }) < count else { return true }
                statusWaiters.append((status, count, continuation))
                return false
            }
            if alreadyObserved { continuation.resume() }
        }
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

    func record(status: DeliveryStatus, workflowError: DeliveryWorkflowError?) {
        let ready = lock.withLock { () -> ([CheckedContinuation<Void, Never>], [CheckedContinuation<Void, Never>]) in
            statuses.append(status)
            if let workflowError { workflowErrors.append(workflowError) }
            let readyStatuses = statusWaiters.filter { waiter in
                statuses.count(where: { value in value == waiter.0 }) >= waiter.1
            }
            statusWaiters.removeAll { waiter in
                statuses.count(where: { $0 == waiter.0 }) >= waiter.1
            }
            let readyErrors = errorWaiters.filter { workflowErrors.contains($0.0) }
            errorWaiters.removeAll { workflowErrors.contains($0.0) }
            return (readyStatuses.map(\.2), readyErrors.map(\.1))
        }
        (ready.0 + ready.1).forEach { $0.resume() }
    }
}

struct FacadeNotifications: DeliveryNotificationAdapter {
    func notifyFailure(title: String, reason: String, noteID: NoteID) async {}
}

actor FacadePreferences: PreferenceStoring {
    var value = PreferenceInput.default
    func load() -> PreferenceInput { value }
    func save(_ input: PreferenceInput) { value = input }
    func reset() { value = .default }
}

actor BlockingFacadePreferences: PreferenceStoring {
    var saveContinuation: CheckedContinuation<Void, Never>?
    var waiters: [CheckedContinuation<Void, Never>] = []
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

actor TestOnboarding: OnboardingStoring {
    var completed = false
    func isComplete() -> Bool { completed }
    func complete() { completed = true }
    func reset() { completed = false }
}

func writeAudioFixture(to url: URL) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
    let writer = try AVAudioFile(forWriting: url, settings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
    ])
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600)!
    buffer.frameLength = 1_600
    buffer.floatChannelData![0].initialize(repeating: 0, count: 1_600)
    try writer.write(from: buffer)
}

actor GatedPlayback: PlaybackAdapter {
    private var remaining = 0
    private var calls = 0
    private var held: [Int: CheckedContinuation<Void, Never>] = [:]
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
    func arm(_ count: Int = 1) { remaining = count; calls = 0 }
    func play(noteID: NoteID, url: URL) -> PlaybackProjection { .init(noteID: noteID, isPlaying: true, elapsedSeconds: 0, durationSeconds: 10) }
    func stop() {}
    func snapshot() async -> PlaybackProjection? {
        if remaining > 0 {
            remaining -= 1; calls += 1
            let call = calls
            await withCheckedContinuation { continuation in
                held[call] = continuation
                let ready = waiters.filter { $0.0 == call }
                waiters.removeAll { $0.0 == call }
                ready.forEach { $0.1.resume() }
            }
        }
        return nil
    }
    func waitForSnapshot(_ call: Int) async {
        if held[call] != nil { return }
        await withCheckedContinuation { waiters.append((call, $0)) }
    }
    func release(_ call: Int) { held.removeValue(forKey: call)?.resume() }
}

#if !WHIM_SYSTEM_SURFACE_TESTS
func relocateLegacyAudio(root: URL) throws {
    let queue = try DatabaseQueue(path: root.appendingPathComponent("whim.sqlite").path)
    try queue.write { db in
        for row in try Row.fetchAll(db, sql: "SELECT id, metadata FROM notes") {
            let id: String = row["id"]
            let metadata: Data = row["metadata"]
            var object = try JSONSerialization.jsonObject(with: metadata) as! [String: Any]
            object["audioURL"] = root.appendingPathComponent("Audio/Notes/\(id).m4a").absoluteString
            try db.execute(sql: "UPDATE notes SET metadata = ? WHERE id = ?", arguments: [try JSONSerialization.data(withJSONObject: object), id])
        }
    }
}
#endif
actor MutablePermissions: PermissionAdapter {
    private var permission = PermissionStatus.denied
    func grant() { permission = .granted }
    func status(_ kind: PermissionKind) -> PermissionStatus { permission }
    func request(_ kind: PermissionKind) -> PermissionStatus { permission }
    func openSettings() {}
}

actor GatedWaveform: AudioWaveformAdapter {
    private var continuation: CheckedContinuation<Void, Never>?
    private var started = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func waveform(at url: URL) async -> [Float] {
        started = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            waiters.forEach { $0.resume() }; waiters.removeAll()
        }
        return Array(repeating: 0.5, count: 64)
    }
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { continuation?.resume(); continuation = nil }
}

actor InlinePlaybackHardware: PlaybackAdapter {
    private var value: PlaybackProjection?
    private var gate = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func play(noteID: NoteID, url: URL) -> PlaybackProjection {
        let next = PlaybackProjection(noteID: noteID, isPlaying: true, elapsedSeconds: 0, durationSeconds: 10)
        value = next; return next
    }
    func stop() { value = nil }
    func arm() { gate = true }
    func snapshot() async -> PlaybackProjection? {
        let old = value
        if gate {
            gate = false
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                waiters.forEach { $0.resume() }; waiters.removeAll()
            }
        }
        return old
    }
    func waitUntilHeld() async {
        if continuation != nil { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { continuation?.resume(); continuation = nil }
}

actor NavigationPlayback: PlaybackAdapter {
    private(set) var stopCount = 0
    private var playing: PlaybackProjection?
    private var armed = false
    private var held: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func play(noteID: NoteID, url: URL) -> PlaybackProjection {
        let projection = PlaybackProjection(noteID: noteID, isPlaying: true, elapsedSeconds: 0, durationSeconds: 10)
        playing = projection
        return projection
    }
    func snapshot() -> PlaybackProjection? { playing }
    func arm() { armed = true }
    func stop() async {
        stopCount += 1
        playing = nil
        guard armed else { return }
        armed = false
        await withCheckedContinuation { continuation in
            held = continuation
            waiters.forEach { $0.resume() }; waiters.removeAll()
        }
    }
    func waitUntilHeld() async {
        if held != nil { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { held?.resume(); held = nil }
}

struct FailingRecoveryOwnership: AudioFileManaging {
    let base: AudioFileStore
    var beforeClaim: @Sendable () throws -> Void = { throw POSIXError(.EIO) }
    func claimOwnership(noteID: NoteID) throws -> AudioFileOwnership? {
        try beforeClaim()
        return try base.claimOwnership(noteID: noteID)
    }
    func deleteTemporary(sessionID: RecordingSessionID) throws { try base.deleteTemporary(sessionID: sessionID) }
    func audioError(at url: URL) -> LocalAudioError? { base.audioError(at: url) }
    func durableNoteIDs() throws -> [NoteID] { try base.durableNoteIDs() }
    func durableAudio(noteID: NoteID) throws -> FinalizedAudio? { try base.durableAudio(noteID: noteID) }
    func audioURL(for id: NoteID) -> URL { base.audioURL(for: id) }
    func temporaryURL(for id: RecordingSessionID) throws -> URL { try base.temporaryURL(for: id) }
    func finalize(sessionID: RecordingSessionID, noteID: NoteID) throws -> FinalizedAudio { try base.finalize(sessionID: sessionID, noteID: noteID) }
    func makeDeliveredProtectionStrict(noteID: NoteID) throws { try base.makeDeliveredProtectionStrict(noteID: noteID) }
    func delete(noteID: NoteID) throws { try base.delete(noteID: noteID) }
    func playablePartial(sessionID: RecordingSessionID) throws -> PartialAudio? { try base.playablePartial(sessionID: sessionID) }
}

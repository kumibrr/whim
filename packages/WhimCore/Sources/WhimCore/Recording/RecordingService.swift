import Foundation

public struct RecordingSnapshot: Sendable, Equatable {
    public let sessionID: RecordingSessionID
    public let noteID: NoteID
    public let source: CaptureSource
    public let createdAt: Date

    public init(sessionID: RecordingSessionID, noteID: NoteID, source: CaptureSource, createdAt: Date) {
        self.sessionID = sessionID
        self.noteID = noteID
        self.source = source
        self.createdAt = createdAt
    }
}

/// UI-safe progress shared by iPhone, Watch, and Live Activity clients.
public enum RecordingServiceEvent: Sendable, Equatable {
    case elapsed(TimeInterval)
    case peakPower(Float)
    case signal(RecordingSignal)
    case routeChanged
    case maximumDurationWarning
    case finalized(Note?)
    case finalizationFailed
}

public enum RecordingServiceError: Error, Sendable, Equatable {
    case encoderFailed
    case eventStreamEnded
}

/// System boundary for the activity associated with one canonical Recording Session.
/// Implementations must make ending an absent or already-ended session harmless.
public protocol RecordingActivityManaging: Sendable {
    func start(_ recording: RecordingSnapshot) async throws
    func update(sessionID: RecordingSessionID, signal: RecordingSignal) async
    func end(sessionID: RecordingSessionID) async
    func scheduleEnd(sessionID: RecordingSessionID) async
}

public extension RecordingActivityManaging {
    func scheduleEnd(sessionID: RecordingSessionID) async { await end(sessionID: sessionID) }
}

public actor RecordingService {
    private typealias EncoderMetrics = (duration: TimeInterval, peakPowerDBFS: Float)

    private let activity: (any RecordingActivityManaging)?
    private var ownership: AudioFileOwnership?
    private let recorder: any AudioRecorder
    private let store: any WhimStore
    private let files: any AudioFileManaging
    private let now: @Sendable () -> Date
    private let timestampTitle: @Sendable (Date) -> String
    private let serviceEvents: AsyncStream<RecordingServiceEvent>
    private let serviceEventContinuation: AsyncStream<RecordingServiceEvent>.Continuation
    private var active: RecordingSnapshot?
    private var activating: RecordingSnapshot?
    private var startTask: Task<RecordingSnapshot, Error>?
    private var recorderEventTask: Task<Void, Never>?
    private let activityMeasurements: AsyncStream<(RecordingSessionID, RecordingSignal)>
    private let activityMeasurementContinuation: AsyncStream<(RecordingSessionID, RecordingSignal)>.Continuation
    private var activityUpdateTask: Task<Void, Never>?
    private var finalizationTask: Task<Note?, Error>?
    private var discardTask: Task<Void, Error>?
    private var encoderCompletion: EncoderMetrics?
    private var encoderFailure: RecordingServiceError?
    private var encoderWaiter: CheckedContinuation<EncoderMetrics, Error>?
    private var recorderStreamEnded = false
    private var warningEmitted = false
    private var maximumStopRequested = false
    private var interruptionDuringActivation = false
    private var silencePolicy: SilenceAutoStopPolicy?

    public init(
        recorder: any AudioRecorder,
        store: any WhimStore,
        files: any AudioFileManaging,
        activity: (any RecordingActivityManaging)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        timestampTitle: @escaping @Sendable (Date) -> String = {
            $0.formatted(date: .abbreviated, time: .shortened)
        }
    ) {
        self.activity = activity
        self.recorder = recorder
        self.store = store
        self.files = files
        self.now = now
        self.timestampTitle = timestampTitle
        let pair = AsyncStream.makeStream(of: RecordingServiceEvent.self)
        serviceEvents = pair.stream
        serviceEventContinuation = pair.continuation
        let measurements = AsyncStream.makeStream(of: (RecordingSessionID, RecordingSignal).self,
            bufferingPolicy: .bufferingNewest(1))
        activityMeasurements = measurements.stream
        activityMeasurementContinuation = measurements.continuation
    }

    deinit {
        activityUpdateTask?.cancel()
        activityMeasurementContinuation.finish()
    }

    public func events() -> AsyncStream<RecordingServiceEvent> { serviceEvents }
    public func snapshot() -> RecordingSnapshot? { active ?? activating }

    public func start(source: CaptureSource, autoStop: WatchRecordingPreferences? = nil) async throws -> RecordingSnapshot {
        if let discardTask { try await discardTask.value }
        if let active { return active }
        if let startTask { return try await startTask.value }
        try autoStop?.validate()
        silencePolicy = source == .appleWatch && autoStop?.autoStopEnabled == true
            ? autoStop.map { SilenceAutoStopPolicy(preferences: $0) } : nil

        #if DEBUG
        CaptureLatencyProbe.shared.begin()
        #endif
        let snapshot = RecordingSnapshot(sessionID: RecordingSessionID(), noteID: NoteID(),
            source: source, createdAt: now())
        let task = Task { try await self.activate(snapshot) }
        startTask = task
        do {
            let started = try await task.value
            startTask = nil
            return started
        } catch {
            startTask = nil
            throw error
        }
    }

    private func activate(_ snapshot: RecordingSnapshot) async throws -> RecordingSnapshot {
        let session = RecordingSession(id: snapshot.sessionID, noteID: snapshot.noteID,
            createdAt: snapshot.createdAt, source: snapshot.source)
        do {
            guard let ownership = try files.claimOwnership(noteID: snapshot.noteID) else {
                throw RecordingServiceError.encoderFailed
            }
            self.ownership = ownership
            try await store.saveRecordingSession(session)
            #if DEBUG
            CaptureLatencyProbe.shared.mark(.sessionPersisted)
            #endif
            encoderCompletion = nil
            encoderFailure = nil
            encoderWaiter = nil
            warningEmitted = false
            maximumStopRequested = false
            interruptionDuringActivation = false
            activating = snapshot
            try await activity?.start(snapshot)
            beginConsumingRecorderEvents()
            try await recorder.start(at: files.temporaryURL(for: snapshot.sessionID))
            active = snapshot
            activating = nil
            if interruptionDuringActivation {
                interruptionDuringActivation = false
                Task { try? await self.handleInterruption() }
            }
            return snapshot
        } catch {
            activating = nil
            silencePolicy = nil
            interruptionDuringActivation = false
            encoderCompletion = nil
            encoderFailure = nil
            encoderWaiter = nil
            await recorder.discard()
            await activity?.end(sessionID: snapshot.sessionID)
            try? files.deleteTemporary(sessionID: snapshot.sessionID)
            try? await store.discardRecordingSession(sessionID: snapshot.sessionID)
            ownership = nil
            throw error
        }
    }

    public func stop() async throws -> Note? {
        try await beginFinalization(outcome: .completed)
    }

    /// A delayed caller can stop only the Recording Session it owns.
    public func stop(sessionID: RecordingSessionID) async throws -> Note? {
        if let startTask { _ = try await startTask.value }
        guard active?.sessionID == sessionID, discardTask == nil else { return nil }
        return try await beginFinalization(outcome: .completed)
    }

    public func handleInterruption() async throws -> Note? {
        try await beginFinalization(outcome: .interrupted)
    }

    private func beginFinalization(outcome: CaptureOutcome) async throws -> Note? {
        if let discardTask {
            try await discardTask.value
            return nil
        }
        if let startTask { _ = try await startTask.value }
        if let finalizationTask { return try await finalizationTask.value }
        guard let snapshot = active else { return nil }

        silencePolicy = nil
        let task = Task { try await self.finalize(snapshot, outcome: outcome) }
        finalizationTask = task
        do {
            let note = try await task.value
            finalizationTask = nil
            return note
        } catch {
            finalizationTask = nil
            throw error
        }
    }

    public func discard() async throws {
        if let discardTask { return try await discardTask.value }
        if let startTask { _ = try await startTask.value }
        if let finalizationTask {
            _ = try await finalizationTask.value
            return
        }
        guard let snapshot = active else { return }
        silencePolicy = nil
        active = nil
        let task = Task { try await self.performDiscard(snapshot) }
        discardTask = task
        do {
            try await task.value
            discardTask = nil
        } catch {
            discardTask = nil
            throw error
        }
    }

    private func performDiscard(_ snapshot: RecordingSnapshot) async throws {
        defer { ownership = nil }
        await recorder.discard()
        await activity?.end(sessionID: snapshot.sessionID)
        try files.deleteTemporary(sessionID: snapshot.sessionID)
        try await store.discardRecordingSession(sessionID: snapshot.sessionID)
    }

    private func beginConsumingRecorderEvents() {
        guard recorderEventTask == nil else { return }
        // ActivityKit publication must never hold up microphone progress, encoder
        // completion, or interruption handling. Keep only the newest waiting sample.
        if let activity {
            let measurements = activityMeasurements
            activityUpdateTask = Task {
                for await (sessionID, signal) in measurements {
                    guard !Task.isCancelled else { break }
                    await activity.update(sessionID: sessionID, signal: signal)
                }
            }
        }
        let recorder = recorder
        recorderEventTask = Task { [weak self] in
            let events = await recorder.events()
            for await event in events { await self?.consume(event) }
            await self?.recorderEventsEnded()
        }
    }

    private func consume(_ event: RecordingEvent) {
        let captureExists = active != nil || activating != nil
        switch event {
        case .meter(let elapsed, let power):
            guard captureExists, silencePolicy?.consume(elapsed: elapsed, peakPowerDBFS: power) == true,
                  let session = active ?? activating else { return }
            silencePolicy = nil
            Task { try? await self.stop(sessionID: session.sessionID) }
        case .elapsed(let elapsed):
            guard captureExists, elapsed.isFinite, elapsed >= 0 else { return }
            serviceEventContinuation.yield(.elapsed(elapsed))
            let warningTime = RecordingLimits.maximumDuration.timeInterval
                - RecordingLimits.warningLeadTime.timeInterval
            if elapsed >= warningTime, !warningEmitted {
                warningEmitted = true
                serviceEventContinuation.yield(.maximumDurationWarning)
            }
            if elapsed >= RecordingLimits.maximumDuration.timeInterval, !maximumStopRequested {
                maximumStopRequested = true
                if let session = active ?? activating {
                    Task { try? await self.stop(sessionID: session.sessionID) }
                }
            }
        case .signal(let signal):
            guard captureExists else { return }
            if let session = active ?? activating {
                activityMeasurementContinuation.yield((session.sessionID, signal))
            }
            serviceEventContinuation.yield(.signal(signal))
        case .peakPower(let power):
            guard captureExists else { return }
            if let session = active ?? activating {
                activityMeasurementContinuation.yield((session.sessionID,
                    RecordingSignal(peakPowerDBFS: power, tone: 0)))
            }
            serviceEventContinuation.yield(.peakPower(power))
        case .routeChanged:
            guard captureExists else { return }
            silencePolicy?.invalidateTiming()
            serviceEventContinuation.yield(.routeChanged)
        case .interruption:
            guard captureExists else { return }
            silencePolicy = nil
            if activating != nil {
                interruptionDuringActivation = true
            } else {
                Task { try? await self.handleInterruption() }
            }
        case .encoderCompleted(let duration, let peakPowerDBFS):
            guard captureExists else { return }
            guard encoderCompletion == nil, encoderFailure == nil else { return }
            let metrics = EncoderMetrics(duration: duration, peakPowerDBFS: peakPowerDBFS)
            encoderCompletion = metrics
            encoderWaiter?.resume(returning: metrics)
            encoderWaiter = nil
        case .failure:
            guard captureExists else { return }
            failEncoderWaiter(with: .encoderFailed)
        }
    }

    private func recorderEventsEnded() {
        recorderStreamEnded = true
        failEncoderWaiter(with: .eventStreamEnded)
    }

    private func failEncoderWaiter(with error: RecordingServiceError) {
        guard encoderCompletion == nil, encoderFailure == nil else { return }
        encoderFailure = error
        encoderWaiter?.resume(throwing: error)
        encoderWaiter = nil
    }

    private func waitForEncoderCompletion() async throws -> EncoderMetrics {
        if let encoderCompletion { return encoderCompletion }
        if let encoderFailure { throw encoderFailure }
        return try await withCheckedThrowingContinuation { encoderWaiter = $0 }
    }

    private func save(_ snapshot: RecordingSnapshot, outcome: CaptureOutcome) async throws -> Note {
        let audio = try files.finalize(sessionID: snapshot.sessionID, noteID: snapshot.noteID)
        let note = try await store.saveFinalized(FinalizedRecording(id: snapshot.noteID, recordingSessionID: snapshot.sessionID,
            title: timestampTitle(snapshot.createdAt), titleSource: .timestamp, createdAt: snapshot.createdAt,
            duration: audio.duration, source: snapshot.source, captureOutcome: outcome, requiresReview: false,
            audioURL: audio.url))
        // The Note is safe now, so its safety copy can go. Recovery removes one that survives this.
        try? files.deleteTemporary(sessionID: snapshot.sessionID)
        return note
    }

    private func finalize(_ snapshot: RecordingSnapshot, outcome: CaptureOutcome) async throws -> Note? {
        defer { ownership = nil }
        if recorderStreamEnded { encoderFailure = .eventStreamEnded }
        do {
            if encoderCompletion == nil, encoderFailure == nil {
                try await recorder.stop()
            }
            let metrics = try await waitForEncoderCompletion()
            if metrics.duration < RecordingLimits.silenceDiscardDuration.timeInterval
                && metrics.peakPowerDBFS <= RecordingLimits.meaningfulPeakPowerDBFS {
                try files.deleteTemporary(sessionID: snapshot.sessionID)
                try await store.discardRecordingSession(sessionID: snapshot.sessionID)
                await activity?.scheduleEnd(sessionID: snapshot.sessionID)
                active = nil
                serviceEventContinuation.yield(.finalized(nil))
                return nil
            }
            let note = try await save(snapshot, outcome: outcome)
            await activity?.scheduleEnd(sessionID: snapshot.sessionID)
            active = nil
            serviceEventContinuation.yield(.finalized(note))
            return note
        } catch {
            await activity?.end(sessionID: snapshot.sessionID)
            // Until this returns, a new recording must not start: discard() below would end it.
            defer { active = nil }
            let localError: LocalAudioError
            if let posix = error as? POSIXError, posix.code == .ENOSPC {
                localError = .storageFull
            } else if error is RecordingServiceError {
                localError = .unreadable
            } else {
                localError = .durabilityFailure
            }
            if error is RecordingServiceError {
                await recorder.discard()
                // Capture broke, but its safety copy may hold what was recorded until then.
                if (try? files.safetyCopySessionIDs().contains(snapshot.sessionID)) == true,
                   (try? files.playablePartial(sessionID: snapshot.sessionID)) != nil,
                   let note = try? await save(snapshot, outcome: .interrupted) {
                    serviceEventContinuation.yield(.finalized(note))
                    return note
                }
            }
            try? await store.recordSessionError(localError, sessionID: snapshot.sessionID)
            serviceEventContinuation.yield(.finalizationFailed)
            throw error
        }
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let components = self.components
        return TimeInterval(components.seconds) + TimeInterval(components.attoseconds) / 1e18
    }
}

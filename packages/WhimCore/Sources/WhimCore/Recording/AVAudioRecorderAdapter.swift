import AVFoundation
import Foundation

public enum AVAudioRecorderAdapterError: Error, Sendable {
    case couldNotStart
}

public enum AudioRecorderHardwareEvent: Sendable {
    case finished(successfully: Bool)
    case failed
    case interrupted
}

/// Injectable system boundary around `AVAudioRecorder`. Tests supply deterministic hardware;
/// production uses the private AVFoundation implementation below.
public protocol AudioRecorderHardware: AnyObject, Sendable {
    var isRecording: Bool { get }
    var elapsedTime: TimeInterval { get }
    var peakPowerDBFS: Float { get }
    var signal: RecordingSignal? { get }
    func setEventHandler(_ handler: @escaping @Sendable (AudioRecorderHardwareEvent) -> Void)
    func prepareToRecord() -> Bool
    func record() -> Bool
    func updateMeters()
    /// Completes the file and reports `.finished`, but leaves the microphone running until `stop`.
    func finish()
    func stop()
    func deleteRecording() -> Bool
}

public extension AudioRecorderHardware {
    var signal: RecordingSignal? { nil }
    func finish() { stop() }
}

public typealias AudioRecorderHardwareFactory = @Sendable (URL) throws -> any AudioRecorderHardware

enum RecordingEncoding {
    static var settings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            // AAC at 16 kHz mono must use a bitrate supported by that format.
            AVEncoderBitRateKey: 32_000,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
    }
}

/// The platform microphone boundary. AVFoundation owns encoding and closes the AAC writer
/// before `encoderCompleted` is emitted.
public final class AVAudioRecorderAdapter: NSObject, AudioRecorder, @unchecked Sendable {
    private let lock = NSLock()
    private let operationLock = NSLock()
    private let makeHardware: AudioRecorderHardwareFactory
    private let deactivateSessionOverride: (@Sendable () -> Void)?
    private let endSound: (any EndSound)?
    private let noise: RecordingNoise?
    private let eventStream: AsyncStream<RecordingEvent>
    private let continuation: AsyncStream<RecordingEvent>.Continuation
    private var hardware: (any AudioRecorderHardware)?
    private var generation: UUID?
    private var meterTask: Task<Void, Never>?
    private var maximumPeakPowerDBFS: Float = -160
    private var failed = false // Under `lock`: capture broke and awaits discard().
    private var closing: (any AudioRecorderHardware)? // Under `lock`: complete, but its microphone still runs.
    private var release: UUID? // Under `lock`: the pending release of the audio session.
    private var notificationTokens: [NSObjectProtocol] = []

    public override convenience init() { self.init(endSound: nil) }

    public convenience init(endSound: (any EndSound)?, noise: RecordingNoise? = nil) {
        #if os(iOS)
        self.init(makeHardware: { PCMRecorderHardware(url: $0, input: RestartingPCMInput(
            // After a switch, iOS offers no usable input format until the session is active again.
            beforeRestart: { try IPhoneAudioSessionAdapter(playsSound: Self.playsSound(endSound, noise)).activate() },
            makeInput: { SystemPCMInput() }), onWrite: { noise?.wrote() }) }, endSound: endSound, noise: noise)
        #else
        self.init(makeHardware: { try AVFoundationRecorderHardware(url: $0) }, endSound: endSound, noise: noise)
        #endif
    }

    public init(
        makeHardware: @escaping AudioRecorderHardwareFactory,
        deactivateSession: (@Sendable () -> Void)? = nil,
        endSound: (any EndSound)? = nil,
        noise: RecordingNoise? = nil
    ) {
        self.makeHardware = makeHardware
        self.deactivateSessionOverride = deactivateSession
        self.endSound = endSound
        self.noise = noise
        let pair = AsyncStream.makeStream(of: RecordingEvent.self)
        eventStream = pair.stream
        continuation = pair.continuation
        super.init()
        installAudioSessionNotifications()
    }

    deinit {
        meterTask?.cancel()
        for token in notificationTokens { NotificationCenter.default.removeObserver(token) }
        continuation.finish()
    }

    public func events() async -> AsyncStream<RecordingEvent> { eventStream }

    public func start(at url: URL) async throws {
        try operationLock.withLock {
            cancelRelease()
            endSound?.prepare()
            noise?.begin()
            #if os(watchOS)
            try WatchAudioSessionAdapter().activate()
            #elseif os(iOS)
            do { try IPhoneAudioSessionAdapter(playsSound: Self.playsSound(endSound, noise)).activate() }
            catch { endSound?.stop(); noise?.stop(); throw error }
            #endif

            do {
                guard lock.withLock({ self.hardware == nil }) else {
                    throw AVAudioRecorderAdapterError.couldNotStart
                }
                let hardware = try makeHardware(url)
                let generation = UUID()
                hardware.setEventHandler { [weak self] event in
                    self?.handle(event, generation: generation)
                }
                lock.withLock {
                    self.hardware = hardware
                    self.generation = generation
                    maximumPeakPowerDBFS = -160
                    failed = false
                }
                guard hardware.prepareToRecord(), hardware.record() else {
                    clear(generation: generation)
                    throw AVAudioRecorderAdapterError.couldNotStart
                }
                beginMetering(generation: generation)
                endSound?.load()
            } catch {
                endSound?.stop()
                noise?.stopAndWait()
                deactivateAudioSession()
                throw error
            }
        }
    }

    public func stop() async throws {
        try operationLock.withLock {
            let current = lock.withLock { () -> ((any AudioRecorderHardware), UUID)? in
                guard let hardware, let generation else { return nil }
                return (hardware, generation)
            }
            guard let (hardware, generation) = current else {
                throw AVAudioRecorderAdapterError.couldNotStart
            }
            sampleMeters(generation: generation)
            cancelMetering(generation: generation)
            noise?.stop()
            end(hardware)
        }
    }

    /// The end sound needs the microphone to keep running: in the background, iOS lets an app
    /// continue its audio, but not reliably start again once it has gone quiet.
    private func end(_ hardware: any AudioRecorderHardware) {
        guard endSound?.isActive == true else { return hardware.stop() }
        lock.withLock { closing = hardware }
        hardware.finish()
    }

    private func closeMicrophone() {
        lock.withLock { () -> (any AudioRecorderHardware)? in defer { closing = nil }; return closing }?.stop()
    }

    /// Under `operationLock`. The caller now owns the audio session.
    private func cancelRelease() {
        lock.withLock { release = nil }
        endSound?.stop()
        closeMicrophone()
    }

    private static func playsSound(_ endSound: (any EndSound)?, _ noise: RecordingNoise?) -> Bool {
        endSound?.isActive == true || noise?.isActive == true
    }

    public func discard() async {
        // A capture that broke ends here too. Its speaker did not choose to stop, so they should hear it.
        let broke = lock.withLock { defer { failed = false }; return failed }
        operationLock.withLock {
            noise?.stop()
            let current = lock.withLock { () -> ((any AudioRecorderHardware)?, Task<Void, Never>?) in
                let current = (hardware, meterTask)
                hardware = nil
                generation = nil
                meterTask = nil
                maximumPeakPowerDBFS = -160
                return current
            }
            current.1?.cancel()
            if let hardware = current.0 { if broke { end(hardware) } else { hardware.stop() } }
            _ = current.0?.deleteRecording()
            if !broke {
                cancelRelease()
                noise?.stopAndWait()
                deactivateAudioSession()
            }
        }
        if broke { releaseSessionAfterSound() }
    }

    private func handle(_ event: AudioRecorderHardwareEvent, generation: UUID) {
        switch event {
        case .finished(let successfully):
            let terminal = lock.withLock { () -> (Task<Void, Never>?, TimeInterval, Float)? in
                guard self.generation == generation, let hardware else { return nil }
                let terminal = (meterTask, hardware.elapsedTime, maximumPeakPowerDBFS)
                meterTask = nil
                self.hardware = nil
                self.generation = nil
                failed = !successfully
                return terminal
            }
            guard let (meterTask, duration, peak) = terminal else { return }
            meterTask?.cancel()
            noise?.stop()
            if successfully {
                releaseSessionAfterSound()
                continuation.yield(.encoderCompleted(duration: duration, peakPowerDBFS: peak))
            } else {
                // RecordingService discards this capture next, which releases the session.
                continuation.yield(.failure)
            }
        case .interrupted:
            guard lock.withLock({ self.generation == generation }) else { return }
            noise?.stop()
            continuation.yield(.interruption)
        case .failed:
            let isCurrent = lock.withLock { () -> Bool in
                guard self.generation == generation else { return false }
                failed = true
                return true
            }
            guard isCurrent else { return }
            noise?.stop()
            cancelMetering(generation: generation)
            continuation.yield(.failure)
        }
    }

    private func beginMetering(generation: UUID) {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                self?.sampleMeters(generation: generation)
            }
        }
        lock.withLock {
            meterTask?.cancel()
            meterTask = task
        }
    }

    private func cancelMetering(generation: UUID) {
        let task = lock.withLock { () -> Task<Void, Never>? in
            guard self.generation == generation else { return nil }
            let task = meterTask
            meterTask = nil
            return task
        }
        task?.cancel()
    }

    private func sampleMeters(generation: UUID) {
        let sample = lock.withLock { () -> (TimeInterval, Float, RecordingSignal?)? in
            guard self.generation == generation, let hardware, hardware.isRecording else { return nil }
            hardware.updateMeters()
            let power = hardware.peakPowerDBFS
            maximumPeakPowerDBFS = max(maximumPeakPowerDBFS, power)
            return (hardware.elapsedTime, power, hardware.signal)
        }
        guard let sample else { return }
        continuation.yield(.meter(elapsed: sample.0, peakPowerDBFS: sample.1))
        continuation.yield(.elapsed(sample.0))
        if let signal = sample.2 { continuation.yield(.signal(signal)) }
        else { continuation.yield(.peakPower(sample.1)) }
    }

    private func clear(generation: UUID) {
        lock.withLock {
            guard self.generation == generation else { return }
            meterTask?.cancel()
            meterTask = nil
            hardware = nil
            self.generation = nil
            maximumPeakPowerDBFS = -160
        }
    }

    private func installAudioSessionNotifications() {
        #if os(iOS) || os(watchOS)
        let center = NotificationCenter.default
        notificationTokens.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
            object: nil, queue: nil) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.noise?.stop()
            self?.continuation.yield(.interruption)
        })
        notificationTokens.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: nil) { [weak self] _ in
            self?.continuation.yield(.routeChanged)
        })
        #endif
    }

    /// Saving and delivery do not wait for the sound. A new capture cuts it short and keeps the session.
    private func releaseSessionAfterSound() {
        guard endSound != nil || noise != nil else { deactivateAudioSessionIfIdle(); return }
        let id = UUID()
        lock.withLock { release = id }
        let hold = BackgroundHold(reason: "End sound")
        Task.detached(priority: .userInitiated) { [self] in
            let duration = operationLock.withLock { () -> TimeInterval? in
                guard isPending(id) else { return nil }
                noise?.stopAndWait()
                if let duration = endSound?.begin(capturing: true) { return duration }
                // Capture has no route to a headset, for example because it uses the iPhone's microphone.
                closeMicrophone()
                return endSound?.begin(capturing: false)
            }
            if let duration { try? await Task.sleep(for: .seconds(duration + 0.1)) }
            releaseSession(id)
            hold.release()
        }
    }

    private func releaseSession(_ id: UUID) {
        operationLock.withLock {
            guard isPending(id) else { return }
            endSound?.stop()
            closeMicrophone()
            deactivateAudioSession()
            lock.withLock { release = nil }
        }
    }

    private func isPending(_ id: UUID) -> Bool { lock.withLock { release == id } }

    public func waitUntilSessionIsReleased() async {
        guard let id = lock.withLock({ release }) else { return }
        for _ in 0..<80 where isPending(id) { try? await Task.sleep(for: .milliseconds(25)) }
        // The caller has to go on after two seconds at most, so a sound that takes longer is cut.
        releaseSession(id)
    }

    private var isIdle: Bool { lock.withLock { hardware == nil } }

    private func deactivateAudioSessionIfIdle() {
        if Thread.isMainThread {
            Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                self.operationLock.withLock {
                    guard self.isIdle else { return }
                    self.deactivateAudioSession()
                }
            }
            return
        }
        deactivateAudioSession()
    }

    private func deactivateAudioSession() {
        if let deactivateSessionOverride {
            deactivateSessionOverride()
            return
        }
        #if os(watchOS)
        WatchAudioSessionAdapter().deactivate()
        #elseif os(iOS)
        IPhoneAudioSessionAdapter().deactivate()
        #endif
    }
}

/// Guards AVAudioRecorder.currentTime against CoreAudio stream-reconfiguration spikes
/// and preserves the final duration after isRecording flips to false.
struct RecorderElapsedClock: Sendable {
    private var startedAt: TimeInterval?
    private var lastElapsed: TimeInterval = 0
    private var frozenElapsed: TimeInterval?

    mutating func begin(at now: TimeInterval) {
        startedAt = now
        lastElapsed = 0
        frozenElapsed = nil
    }

    mutating func elapsed(reported: TimeInterval, now: TimeInterval, isRecording: Bool) -> TimeInterval {
        if let frozenElapsed { return frozenElapsed }
        guard let startedAt else { return 0 }
        let wallElapsed = max(0, now - startedAt)
        guard isRecording else {
            lastElapsed = max(lastElapsed, wallElapsed)
            return lastElapsed
        }
        let withinWallWindow = reported.isFinite && reported >= 0
            && reported <= wallElapsed + 0.5
            && reported + 1.0 >= wallElapsed
        let next = withinWallWindow ? max(lastElapsed, reported) : max(lastElapsed, wallElapsed)
        lastElapsed = next
        return next
    }

    mutating func freeze(reported: TimeInterval, now: TimeInterval, isRecording: Bool) -> TimeInterval {
        if let frozenElapsed { return frozenElapsed }
        let final = elapsed(reported: reported, now: now, isRecording: isRecording)
        frozenElapsed = final
        return final
    }
}

private final class AVFoundationRecorderHardware: NSObject, AVAudioRecorderDelegate, AudioRecorderHardware,
    @unchecked Sendable {
    private let recorder: AVAudioRecorder
    private let lock = NSLock()
    private var clock = RecorderElapsedClock()
    private var eventHandler: (@Sendable (AudioRecorderHardwareEvent) -> Void)?

    init(url: URL) throws {
        recorder = try AVAudioRecorder(url: url, settings: RecordingEncoding.settings)
        super.init()
        recorder.delegate = self
        recorder.isMeteringEnabled = true
    }

    var isRecording: Bool { recorder.isRecording }
    var elapsedTime: TimeInterval {
        let reported = recorder.currentTime
        let recording = recorder.isRecording
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock { clock.elapsed(reported: reported, now: now, isRecording: recording) }
    }
    var peakPowerDBFS: Float { recorder.peakPower(forChannel: 0) }

    func setEventHandler(_ handler: @escaping @Sendable (AudioRecorderHardwareEvent) -> Void) {
        lock.withLock { eventHandler = handler }
    }
    func prepareToRecord() -> Bool { recorder.prepareToRecord() }
    func record() -> Bool {
        guard recorder.record() else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock { clock.begin(at: now) }
        return true
    }
    func updateMeters() { recorder.updateMeters() }
    func stop() {
        let reported = recorder.currentTime
        let recording = recorder.isRecording
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock { _ = clock.freeze(reported: reported, now: now, isRecording: recording) }
        recorder.stop()
    }
    func deleteRecording() -> Bool { recorder.deleteRecording() }

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let reported = recorder.currentTime
        let recording = recorder.isRecording
        let now = ProcessInfo.processInfo.systemUptime
        let handler = lock.withLock { () -> (@Sendable (AudioRecorderHardwareEvent) -> Void)? in
            _ = clock.freeze(reported: reported, now: now, isRecording: recording)
            return eventHandler
        }
        handler?(.finished(successfully: flag))
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        lock.withLock { eventHandler }?(.failed)
    }
}

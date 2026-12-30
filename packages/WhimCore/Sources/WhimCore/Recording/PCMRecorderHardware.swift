import AVFoundation
import Foundation

/// Raw microphone boundary. The receiver consumes the buffer before returning.
protocol PCMInput: AnyObject, Sendable {
    func start(receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
               interruption: @escaping @Sendable () -> Void) throws
    func stop()
}

/// Keeps capture going when the microphone changes. iOS reports some changes as an engine
/// reconfiguration. In others, such as Control Center changing the sample rate of AirPods, the
/// tap just goes silent while the engine claims to run, so missing buffers are the only signal.
/// Restarts the input in both cases. If no audio returns, capture ends through the interruption
/// path, which saves what was recorded. A session interruption, such as a call, is never contested.
final class RestartingPCMInput: PCMInput, @unchecked Sendable {
    // iOS can need several seconds to settle on a new microphone, so each attempt waits longer.
    static let maximumRestarts = 5
    private let makeInput: @Sendable () -> any PCMInput
    private let stallTimeout: TimeInterval
    private let beforeRestart: @Sendable () throws -> Void
    // Serializes start, restart and stop. Other threads only touch `lastBuffer` and `interrupted`, under `lock`.
    private let queue = DispatchQueue(label: "app.whim.pcm-input")
    private let lock = NSLock()
    private var lastBuffer: TimeInterval = 0
    private var interrupted = false // Under `lock`.
    private var observer: NSObjectProtocol?
    private var hasReceivedAudio = false
    private var input: (any PCMInput)?
    private var generation = 0
    private var restarts = 0
    private var waitingSince: TimeInterval = 0
    private var timer: (any DispatchSourceTimer)?

    init(stallTimeout: TimeInterval = 0.5, beforeRestart: @escaping @Sendable () throws -> Void = {},
         makeInput: @escaping @Sendable () -> any PCMInput) {
        self.stallTimeout = stallTimeout; self.beforeRestart = beforeRestart; self.makeInput = makeInput
    }

    func start(receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
               interruption: @escaping @Sendable () -> Void) throws {
        try queue.sync {
            restarts = 0
            hasReceivedAudio = false
            lock.withLock { lastBuffer = 0; interrupted = false }
            #if os(iOS)
            observer = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                object: nil, queue: nil) { [weak self] notification in
                guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
                self?.sessionInterrupted()
            }
            #endif
            try open(receive: receive, interruption: interruption)
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + stallTimeout, repeating: stallTimeout / 2)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.noteReceivedAudio()
                guard ProcessInfo.processInfo.systemUptime - self.waitingSince > self.allowedSilence else { return }
                self.restart(receive: receive, interruption: interruption)
            }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() { queue.sync { close() } }

    /// AVAudioRecorderAdapter ends the recording. This only keeps a restart from taking the microphone back.
    func sessionInterrupted() {
        lock.withLock { interrupted = true }
        queue.async { [weak self] in self?.close() }
    }

    // Everything below runs on `queue`.
    private var allowedSilence: TimeInterval {
        // A Bluetooth microphone can take a second or two to deliver its first buffer.
        if restarts == 0 { return hasReceivedAudio ? stallTimeout : stallTimeout * 6 }
        return stallTimeout * Double(min(restarts, 4))
    }

    private func noteReceivedAudio() {
        let last = lock.withLock { lastBuffer }
        guard last > waitingSince else { return }
        waitingSince = last
        restarts = 0
        hasReceivedAudio = true
    }

    private func open(receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
                      interruption: @escaping @Sendable () -> Void) throws {
        generation += 1
        let current = generation
        let input = makeInput()
        self.input = input
        defer { waitingSince = ProcessInfo.processInfo.systemUptime }
        try input.start(receive: { [weak self] buffer in
            self?.lock.withLock { self?.lastBuffer = ProcessInfo.processInfo.systemUptime }
            receive(buffer)
        }, interruption: { [weak self] in
            self?.queue.async {
                guard let self, self.generation == current else { return }
                self.noteReceivedAudio()
                self.restart(receive: receive, interruption: interruption)
            }
        })
    }

    private func restart(receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
                         interruption: @escaping @Sendable () -> Void) {
        guard !isInterrupted else { return }
        guard restarts < Self.maximumRestarts else {
            close()
            interruption()
            return
        }
        restarts += 1
        input?.stop()
        input = nil
        // A failed start is retried by the timer, because a switch can take a moment to settle.
        waitingSince = ProcessInfo.processInfo.systemUptime
        do {
            try beforeRestart()
            guard !isInterrupted else { return }
            try open(receive: receive, interruption: interruption)
        } catch {}
    }

    private var isInterrupted: Bool { lock.withLock { interrupted } }

    private func close() {
        generation += 1
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        timer?.cancel()
        timer = nil
        input?.stop()
        input = nil
    }
}

final class PCMRecorderHardware: AudioRecorderHardware, @unchecked Sendable {
    private let input: any PCMInput
    private let url: URL
    private let onWrite: @Sendable () -> Void
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private let outputFormat = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
    private var failed = false
    private var active = false
    private var latestSignal: RecordingSignal?
    private var capturedPeak: Float = -160
    private var duration: TimeInterval = 0
    private var handler: (@Sendable (AudioRecorderHardwareEvent) -> Void)?
    /// `onWrite` runs on the capture thread each time captured audio has reached the file.
    init(url: URL, input: any PCMInput, onWrite: @escaping @Sendable () -> Void = {}) {
        self.url = url; self.input = input; self.onWrite = onWrite
    }
    var isRecording: Bool { lock.withLock { active } }
    var elapsedTime: TimeInterval { lock.withLock { duration } }
    var peakPowerDBFS: Float { lock.withLock { capturedPeak } }
    var signal: RecordingSignal? { lock.withLock { latestSignal } }
    func setEventHandler(_ handler: @escaping @Sendable (AudioRecorderHardwareEvent) -> Void) {
        lock.withLock { self.handler = handler }
    }
    func prepareToRecord() -> Bool {
        lock.withLock {
            do { file = try AVAudioFile(forWriting: url, settings: RecordingEncoding.settings); return true }
            catch { return false }
        }
    }
    func record() -> Bool {
        lock.withLock { active = true }
        do {
            try input.start(receive: { [weak self] in self?.receive($0) }, interruption: { [weak self] in self?.interrupted() })
            #if DEBUG
            CaptureLatencyProbe.shared.mark(.audioEngineStarted)
            #endif
            return true
        } catch {
            lock.withLock { active = false; file = nil; converter = nil }
            input.stop()
            return false
        }
    }
    private func receive(_ buffer: AVAudioPCMBuffer) {
        let error = lock.withLock { () -> Bool in
            guard active, !failed, buffer.frameLength > 0 else { return false }
            #if DEBUG
            // Input can deliver its first buffer before start() returns.
            CaptureLatencyProbe.shared.mark(.audioEngineStarted)
            #endif
            do {
                try convert(buffer)
                duration += Double(buffer.frameLength) / buffer.format.sampleRate
                return false
            } catch { return true }
        }
        if error { fail() }
    }

    // Called under lock: encoding and analysis consume the same converted mono PCM.
    private func convert(_ input: AVAudioPCMBuffer?) throws {
        if let input, let current = converter, input.format != current.inputFormat {
            // The input changed its format mid-capture: flush the old converter, then continue the same file.
            try convert(nil)
            converter = nil
        }
        if converter == nil, let input {
            converter = AVAudioConverter(from: input.format, to: outputFormat)
            converter?.primeMethod = .none
            converter?.downmix = true
        }
        guard let converter, let file else {
            if input == nil { return }
            throw AVAudioRecorderAdapterError.couldNotStart
        }
        let capacity = input.map { Int(ceil(Double($0.frameLength) * 16000 / $0.format.sampleRate)) + 128 } ?? 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(capacity)) else {
            throw AVAudioRecorderAdapterError.couldNotStart
        }
        var supplied = false
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, status in
                guard let input else { status.pointee = .endOfStream; return nil }
                guard !supplied else { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return input
            }
            if let error { throw error }
            if status == .error { throw AVAudioRecorderAdapterError.couldNotStart }
            if output.frameLength > 0 {
                try file.write(from: output)
                if input != nil { onWrite() }
                #if DEBUG
                CaptureLatencyProbe.shared.mark(.firstEncodedBuffer)
                #endif
                if input != nil, let channel = output.floatChannelData?[0] {
                    latestSignal = RecordingSignal.measure(Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength))),
                                                           sampleRate: 16000)
                    capturedPeak = max(capturedPeak, latestSignal?.peakPowerDBFS ?? -160)
                }
            }
            if status != .haveData || output.frameLength == 0 { return }
        }
    }

    private func interrupted() {
        let callback = lock.withLock { active ? handler : nil }
        callback?(.interrupted)
    }

    private func fail() {
        let callback = lock.withLock { () -> (@Sendable (AudioRecorderHardwareEvent) -> Void)? in
            guard active, !failed else { return nil }
            failed = true
            return handler
        }
        callback?(.failed)
    }
    func updateMeters() {}
    func stop() {
        complete { input.stop() }
    }
    func finish() { complete {} }
    /// Nothing captured from here on can reach the file, even if the input stays open.
    private func complete(closeInput: () -> Void) {
        let wasActive = lock.withLock { let value = active; active = false; return value }
        closeInput()
        let success = lock.withLock { () -> Bool in
            defer { file = nil; converter = nil }
            do { try convert(nil); return !failed }
            catch { return false }
        }
        if wasActive { lock.withLock { handler }?(.finished(successfully: success)) }
    }
    func deleteRecording() -> Bool { (try? FileManager.default.removeItem(at: url)) != nil }
}

#if os(iOS)
/// A single microphone tap supplies both the AAC writer and the signal measurements.
final class SystemPCMInput: PCMInput, @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var active = false
    private var tapInstalled = false
    private var observer: NSObjectProtocol?

    func start(receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
               interruption: @escaping @Sendable () -> Void) throws {
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw AVAudioRecorderAdapterError.couldNotStart
        }
        node.installTap(onBus: 0, bufferSize: 2048, format: format) { buffer, _ in receive(buffer) }
        tapInstalled = true
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
            object: engine, queue: nil) { [weak self] _ in
                guard let self, self.lock.withLock({ self.active }) else { return }
                // The engine has stopped. RestartingPCMInput restarts capture on the new route.
                interruption()
            }
        do {
            engine.prepare()
            try engine.start()
            lock.withLock { active = true }
        } catch { stop(); throw error }
    }

    func stop() {
        lock.withLock { active = false }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        engine.stop()
    }
    deinit { stop() }
}
#endif

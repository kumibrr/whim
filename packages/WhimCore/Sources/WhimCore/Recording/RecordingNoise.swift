import AVFoundation
import Foundation

/// The headset side of `RecordingNoise`. Every call comes from one queue.
protocol NoiseOutput: AnyObject, Sendable {
    var reachesHeadset: Bool { get }
    var isPlaying: Bool { get }
    func play()
    func silence()
}

/// A soft noise that lets the wearer of a headset hear that a recording is running, so that silence
/// tells them it has stopped. It plays only while captured audio is really being written to the file.
/// Nothing here can fail or delay the recording: its callers never wait for the player.
public final class RecordingNoise: @unchecked Sendable {
    private let isEnabled: @Sendable () -> Bool
    private let output: any NoiseOutput
    private let stallTimeout: TimeInterval
    private let queue = DispatchQueue(label: "app.whim.recording-noise", qos: .userInitiated)
    private let lock = NSLock()
    private var active = false // Under `lock`, like `lastWrite`.
    private var lastWrite: TimeInterval?
    private var timer: (any DispatchSourceTimer)? // On `queue`.
    private var observer: (any NSObjectProtocol)?

    init(stallTimeout: TimeInterval = 1, output: any NoiseOutput, isEnabled: @escaping @Sendable () -> Bool) {
        self.stallTimeout = stallTimeout
        self.output = output
        self.isEnabled = isEnabled
        #if os(iOS)
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
            object: nil, queue: nil) { [weak self] _ in self?.routeChanged() }
        #endif
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        timer?.cancel()
    }

    /// The choice made for the current recording. It also decides which audio session capture needs.
    var isActive: Bool { lock.withLock { active } }

    /// Reads the setting once for a new recording.
    func begin() {
        let enabled = isEnabled()
        lock.withLock { active = enabled; lastWrite = nil }
        guard enabled else { return }
        queue.async { [self] in
            timer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: stallTimeout / 5)
            timer.setEventHandler { [weak self] in self?.update() }
            self.timer = timer
            timer.resume()
        }
    }

    /// Captured audio has reached the file. Runs on the capture thread.
    func wrote() { lock.withLock { if active { lastWrite = ProcessInfo.processInfo.systemUptime } } }

    func routeChanged() { queue.async { [weak self] in self?.update() } }

    func stop() {
        guard lock.withLock({ defer { active = false }; return active }) else { return }
        queue.async { [self] in
            // A new recording may already have started.
            if !isActive { timer?.cancel(); timer = nil }
            update()
        }
    }

    /// Returns when the noise is off. The end sound and the release of the audio session wait for this.
    func stopAndWait() {
        stop()
        queue.sync {}
    }

    private func update() {
        let writing = lock.withLock { () -> Bool in
            guard active, let lastWrite else { return false }
            return ProcessInfo.processInfo.systemUptime - lastWrite < stallTimeout
        }
        let playing = output.isPlaying
        if writing, output.reachesHeadset {
            if !playing { output.play() }
        } else if playing {
            output.silence()
        }
    }
}

/// Low-passed noise, made here so that the app needs no audio asset.
enum NoiseTone {
    static let sampleRate = 22_050
    static let duration = 6

    static func samples() -> [Int16] {
        let count = duration * sampleRate, overlap = sampleRate / 2
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15 // Fixed, so that the noise is always the same.
        func white() -> Double {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Double(state >> 11) / Double(UInt64(1) << 53) * 2 - 1
        }
        let low = 1 - exp(-2 * .pi * 900 / Double(sampleRate)), high = 1 - exp(-2 * .pi * 120 / Double(sampleRate))
        var first = 0.0, second = 0.0, rumble = 0.0
        let raw = (0..<count + overlap).map { _ -> Double in
            first += low * (white() - first)
            second += low * (first - second)
            rumble += high * (second - rumble)
            return second - rumble
        }
        // The end fades into the start, so that the loop has no seam.
        let loop = (0..<count).map { index -> Double in
            guard index < overlap else { return raw[index] }
            let position = Double(index) / Double(overlap) * .pi / 2
            return raw[index] * sin(position) + raw[count + index] * cos(position)
        }
        let level = (loop.reduce(0) { $0 + $1 * $1 } / Double(count)).squareRoot()
        return loop.map { Int16(max(-0.12, min(0.12, $0 / level * 0.02)) * Double(Int16.max)) }
    }
}

#if os(iOS)
/// Plays only when sound goes to a headset, never through the iPhone's own speaker.
final class HeadsetNoiseOutput: NoiseOutput, @unchecked Sendable {
    private var player: AVAudioPlayer?

    var reachesHeadset: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { HeadsetEndSound.isHeadset($0.portType) }
    }
    var isPlaying: Bool { player?.isPlaying ?? false }

    func play() {
        if player == nil {
            player = try? AVAudioPlayer(data: WaveFile.data(NoiseTone.samples(), sampleRate: NoiseTone.sampleRate))
            player?.numberOfLoops = -1
        }
        player?.volume = 0
        guard player?.play() == true else { player = nil; return }
        player?.setVolume(1, fadeDuration: 0.5)
    }

    func silence() {
        // Without a headset the noise would now come out of the iPhone, so it ends without a fade.
        if reachesHeadset {
            player?.setVolume(0, fadeDuration: 0.1)
            Thread.sleep(forTimeInterval: 0.1)
        }
        player?.stop()
        player = nil
    }
}

extension RecordingNoise {
    public convenience init(isEnabled: @escaping @Sendable () -> Bool) {
        self.init(output: HeadsetNoiseOutput(), isEnabled: isEnabled)
    }
}
#endif

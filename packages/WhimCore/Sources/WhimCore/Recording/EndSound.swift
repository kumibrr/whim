import AVFoundation
import Foundation
import os

/// A short sound that tells the wearer of a headset that capture has ended.
public protocol EndSound: Sendable {
    /// The choice made for the current recording. It also decides which audio session capture needs.
    var isActive: Bool { get }
    /// Reads the setting once for a new recording.
    func prepare()
    /// Gets the sound ready while capture runs, so that it can start at once later.
    func load()
    /// Starts the sound and returns its length, or nil if none can play.
    /// `capturing`: the microphone still runs, so the audio session must stay as it is.
    func begin(capturing: Bool) -> TimeInterval?
    func stop()
}

/// Two falling notes, made here so that the app needs no audio asset.
enum EndSoundTone {
    static let sampleRate = 44_100
    // The leading silence keeps Bluetooth devices from swallowing the first note.
    static let duration: TimeInterval = 0.6

    static func wave() -> Data {
        var samples = [Int16](repeating: 0, count: Int(duration * Double(sampleRate)))
        for (start, frequency) in [(0.15, 880.0), (0.32, 587.33)] {
            let first = Int(start * Double(sampleRate)), count = Int(0.16 * Double(sampleRate))
            for index in 0..<count {
                let time = Double(index) / Double(sampleRate)
                let fade = min(1, time / 0.01, (0.16 - time) / 0.05)
                samples[first + index] = Int16(sin(2 * .pi * frequency * time) * fade * 0.4 * Double(Int16.max))
            }
        }
        return WaveFile.data(samples, sampleRate: sampleRate)
    }
}

/// Mono 16-bit audio as a WAVE file, which AVAudioPlayer reads from memory.
enum WaveFile {
    static func data(_ samples: [Int16], sampleRate: Int) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); append(36 + bytes); data.append(contentsOf: Array("WAVEfmt ".utf8))
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1)); append(UInt32(sampleRate))
        append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(bytes)
        for sample in samples { append(sample) }
        return data
    }
}

#if os(iOS)
/// Plays only when sound goes to a headset, never through the iPhone's own speaker.
public final class HeadsetEndSound: EndSound, @unchecked Sendable {
    private static let log = Logger(subsystem: "app.whim", category: "end-sound")
    private let isEnabled: @Sendable () -> Bool
    private let lock = NSLock()
    private var active = false // Under `lock`, like `player`.
    private var player: AVAudioPlayer?

    public init(isEnabled: @escaping @Sendable () -> Bool) { self.isEnabled = isEnabled }

    static func isHeadset(_ port: AVAudioSession.Port) -> Bool {
        [.headphones, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .usbAudio].contains(port)
    }

    public var isActive: Bool { lock.withLock { active } }

    public func prepare() {
        let enabled = isEnabled()
        lock.withLock { active = enabled }
    }

    public func load() {
        guard isActive else { return }
        DispatchQueue.global(qos: .utility).async { [self] in
            guard let player = makePlayer() else { return }
            player.prepareToPlay()
            lock.withLock { if active, self.player == nil { self.player = player } }
        }
    }

    public func begin(capturing: Bool) -> TimeInterval? {
        guard isActive else { return nil }
        let session = AVAudioSession.sharedInstance()
        if !capturing {
            // Other than during capture, a headset may now play without lending its microphone.
            do {
                try session.setCategory(.playAndRecord, mode: .default,
                    options: [.mixWithOthers, .allowBluetoothHFP, .allowBluetoothA2DP])
            } catch { Self.note("category refused: \((error as NSError).code)"); return nil }
            // The new route may follow late.
            let hasBluetooth = session.availableInputs?.contains { $0.portType == .bluetoothHFP } == true
            for _ in 0..<10 {
                let outputs = session.currentRoute.outputs
                guard outputs.isEmpty || hasBluetooth, !outputs.contains(where: { Self.isHeadset($0.portType) }) else { break }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        let outputs = session.currentRoute.outputs.map(\.portType)
        guard outputs.contains(where: Self.isHeadset) else {
            Self.note("no headset, capturing \(capturing), outputs \(outputs.map(\.rawValue))")
            return nil
        }
        // A player that was ready before an interruption can refuse, so try a new one as well.
        for make in [{ self.lock.withLock { self.player } }, makePlayer] {
            guard let player = make() else { continue }
            guard player.play() else { Self.note("player refused, capturing \(capturing)"); continue }
            lock.withLock { self.player = player }
            Self.note("playing, capturing \(capturing), outputs \(outputs.map(\.rawValue))")
            return player.duration
        }
        return nil
    }

    public func stop() {
        let player = lock.withLock { () -> AVAudioPlayer? in
            defer { self.player = nil; active = false }
            return self.player
        }
        player?.stop()
    }

    private func makePlayer() -> AVAudioPlayer? {
        do { return try AVAudioPlayer(data: EndSoundTone.wave()) }
        catch { Self.note("no player: \((error as NSError).code)"); return nil }
    }

    /// Technical facts only, because the message is readable in the system log.
    static func note(_ message: String) { log.notice("\(message, privacy: .public)") }
}
#endif

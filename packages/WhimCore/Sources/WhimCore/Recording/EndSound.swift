import AVFoundation
import Foundation

/// A short sound that tells the wearer of a headset that capture has ended.
/// `begin` runs after the microphone is closed and before the audio session is released.
public protocol EndSound: Sendable {
    /// Starts the sound and returns its length, or nil if none should play.
    func begin() -> TimeInterval?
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
    private let isEnabled: @Sendable () -> Bool
    private let lock = NSLock()
    private var player: AVAudioPlayer?

    public init(isEnabled: @escaping @Sendable () -> Bool) { self.isEnabled = isEnabled }

    static func isHeadset(_ port: AVAudioSession.Port) -> Bool {
        [.headphones, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .usbAudio].contains(port)
    }

    public func begin() -> TimeInterval? {
        guard isEnabled() else { return nil }
        let session = AVAudioSession.sharedInstance()
        do {
            // The session is still active from capture, so this also works on the Lock Screen,
            // where iOS lets no app start a new exclusive session.
            try session.setCategory(.playAndRecord, mode: .default,
                options: [.mixWithOthers, .allowBluetoothHFP, .allowBluetoothA2DP])
            // Capture's .record category has no output route, so the new route may follow late.
            for _ in 0..<10 where session.currentRoute.outputs.isEmpty { Thread.sleep(forTimeInterval: 0.05) }
            guard session.currentRoute.outputs.contains(where: { Self.isHeadset($0.portType) }) else { return nil }
            let player = try AVAudioPlayer(data: EndSoundTone.wave())
            guard player.play() else { return nil }
            lock.withLock { self.player = player }
            return player.duration
        } catch { return nil }
    }

    public func stop() {
        let player = lock.withLock { () -> AVAudioPlayer? in defer { self.player = nil }; return self.player }
        player?.stop()
    }
}
#endif

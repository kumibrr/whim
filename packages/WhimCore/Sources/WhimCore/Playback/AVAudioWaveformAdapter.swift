import Accelerate
import AVFoundation
import Foundation

/// Decodes bounded PCM chunks on its own actor, independently of capture commands.
public actor AVAudioWaveformAdapter: AudioWaveformAdapter {
    public nonisolated let persistenceVersion: String? = "pcm-peak-64-v1"
    private struct Entry {
        let version: ReadableAudioVersion
        let samples: [Float]
    }
    private var cache: [URL: Entry] = [:]
    private var order: [URL] = []
    public init() {}

    public func waveform(at url: URL) throws -> [Float] {
        try Task.checkCancellation()
        guard let version = ReadableAudioVersion.read(at: url) else { throw WhimServiceError.audioUnavailable }
        if let entry = cache[url], entry.version == version { return entry.samples }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let length = file.length
        guard length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else {
            throw WhimServiceError.audioUnavailable
        }
        let channelCount = Int(buffer.format.channelCount)
        let isAAC = file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC
        var samples = [Float](repeating: 0, count: 64)
        var offset: AVAudioFramePosition = 0
        while offset < length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(4096, length - offset)))
            let frameCount = buffer.frameLength
            guard frameCount > 0, let channels = buffer.floatChannelData else {
                throw WhimServiceError.audioUnavailable
            }
            let end = offset + Int64(frameCount)
            var start = offset
            while start < end {
                let bin = Int(start * 64 / length)
                // Round up to the first frame assigned to the next bin.
                let next = min(end, (Int64(bin + 1) * length + 63) / 64)
                for channel in 0..<channelCount where samples[bin] < 1 {
                    let frames = channels[channel].advanced(by: Int(start - offset))
                    let peak = Self.peak(frames, count: Int(next - start), isAAC: isAAC)
                    samples[bin] = max(samples[bin], min(1, peak))
                }
                start = next
            }
            offset = end
        }
        try Task.checkCancellation()
        guard ReadableAudioVersion.read(at: url) == version else { throw WhimServiceError.audioUnavailable }
        order.removeAll { $0 == url }
        order.append(url)
        cache[url] = Entry(version: version, samples: samples)
        while order.count > 64 { cache.removeValue(forKey: order.removeFirst()) }
        return samples
    }

    private static func peak(_ frames: UnsafePointer<Float>, count: Int, isAAC: Bool) -> Float {
        if isAAC {
            var magnitude: Float = 0
            vDSP_maxmgv(frames, 1, &magnitude, vDSP_Length(count))
            if magnitude.isFinite { return magnitude }
        }
        // Floating-point source files can contain NaN and infinity.
        var magnitude: Float = 0
        for index in 0..<count {
            let frame = frames[index]
            if frame.isFinite { magnitude = max(magnitude, abs(frame)) }
        }
        return magnitude
    }
}

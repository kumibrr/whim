import AVFoundation
import XCTest
@testable import WhimCore

final class AVAudioWaveformAdapterIntegrationTests: XCTestCase {
    func testWaveformMatchesPerFramePeaksAcrossChannelsAndReadBoundaries() async throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 2))
        for frameCount in [17, 65, 4_097, 4_163] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("caf")
            defer { try? FileManager.default.removeItem(at: url) }
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)))
            buffer.frameLength = AVAudioFrameCount(frameCount)
            let channels = try XCTUnwrap(buffer.floatChannelData)
            var expected = [Float](repeating: 0, count: 64)
            for frame in 0..<frameCount {
                channels[0][frame] = frame.isMultiple(of: 11) ? .nan : -Float(frame % 19) / 24
                channels[1][frame] = frame.isMultiple(of: 13) ? -.infinity : Float(frame % 31) / 25
                for channel in 0..<2 {
                    let value = abs(channels[channel][frame])
                    if value.isFinite {
                        let bin = frame * 64 / frameCount
                        expected[bin] = max(expected[bin], min(1, value))
                    }
                }
            }
            do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }

            let waveform = try await AVAudioWaveformAdapter().waveform(at: url)
            XCTAssertEqual(waveform, expected, "Waveform with \(frameCount) stereo frames")
        }
    }

    func testWaveformPreservesSilenceAndPositionOfSound() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for frame in 0..<16000 { samples[frame] = frame < 8000 ? 0.5 : 0 }
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }
        let modified = Date(timeIntervalSince1970: 1_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let adapter = AVAudioWaveformAdapter()
        let result = try await adapter.waveform(at: url)
        XCTAssertEqual(result.count, 64)
        XCTAssertTrue(result.prefix(32).allSatisfy { abs($0 - 0.5) < 0.001 })
        XCTAssertTrue(result.suffix(32).allSatisfy { $0 == 0 })
        for frame in 0..<16000 { samples[frame] = 0 }
        try FileManager.default.removeItem(at: url)
        do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer) }
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        XCTAssertEqual(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size)
        let silence = try await adapter.waveform(at: url)
        XCTAssertEqual(silence, Array(repeating: 0, count: 64))
    }
    func testCorruptAudioCannotBecomeDecorativeSamples() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("not audio".utf8).write(to: url)
        do {
            _ = try await AVAudioWaveformAdapter().waveform(at: url)
            XCTFail("Corrupt audio must fail decoding")
        } catch {}
    }
}

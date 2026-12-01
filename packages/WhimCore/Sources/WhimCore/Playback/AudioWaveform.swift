import Foundation

public enum AudioWaveform: Equatable, Sendable {
    case samples([Float])
    case unavailable
}

public protocol AudioWaveformAdapter: Sendable {
    /// Change this identifier when the generated sample format or algorithm changes.
    var persistenceVersion: String? { get }
    func waveform(at url: URL) async throws -> [Float]
}

public extension AudioWaveformAdapter {
    var persistenceVersion: String? { nil }
}

struct StoredAudioWaveform: Codable {
    let algorithm: String
    let audioVersion: ReadableAudioVersion
    let samples: [Float]

    var isValid: Bool {
        samples.count == 64 && samples.allSatisfy { $0.isFinite && (0...1).contains($0) }
    }
}

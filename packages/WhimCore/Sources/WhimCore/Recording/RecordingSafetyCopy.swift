#if canImport(AudioToolbox)
import AudioToolbox
#endif
import AVFoundation
import Darwin
import Foundation

/// A second file next to a Recording Session's .m4a. An .m4a is playable only after its closing step,
/// so a crash, a kill or an empty battery during capture would lose all of it. The AAC packets of this
/// ADTS file are each readable on their own. A failure here never affects the recording itself.
final class RecordingSafetyCopy: @unchecked Sendable {
    // Writes survive the app being killed at once. Only losing power needs them forced to storage.
    private static let synchronizationInterval: AVAudioFrameCount = 5 * 16_000
    /// `kAudioFileAAC_ADTSType`, which the watchOS SDK does not declare.
    private static let fileType: UInt32 = 0x61647473
    private let url: URL
    private let file: AVAudioFile
    private let queue = DispatchQueue(label: "app.whim.safety-copy", qos: .utility)
    private var unsynchronized: AVAudioFrameCount = 0

    static func url(for recording: URL) -> URL { recording.deletingPathExtension().appendingPathExtension("aac") }
    static func rebuildURL(for recording: URL) -> URL { recording.deletingPathExtension().appendingPathExtension("recovering") }

    init?(of recording: URL) {
        url = Self.url(for: recording)
        var settings = RecordingEncoding.settings
        settings[AVAudioFileTypeKey] = Self.fileType
        guard let file = try? AVAudioFile(forWriting: url, settings: settings) else { return nil }
        self.file = file
    }

    /// Returns false when the copy can no longer be written. What it holds so far stays readable.
    func write(_ buffer: AVAudioPCMBuffer) -> Bool {
        do { try file.write(from: buffer) } catch { return false }
        unsynchronized += buffer.frameLength
        if unsynchronized >= Self.synchronizationInterval {
            unsynchronized = 0
            queue.async { [url] in try? SystemFileDurability().synchronizeFile(at: url) }
        }
        return true
    }

    /// Replaces an unfinished .m4a with one made from its safety copy, without encoding the audio again.
    /// Returns false if there is no usable copy. Throws if there may be one but it could not be converted now.
    static func rebuild(_ recording: URL, durability: any FileDurability) throws -> Bool {
        #if canImport(AudioToolbox)
        let copy = url(for: recording)
        guard FileManager.default.fileExists(atPath: copy.path) else { return false }
        let descriptor = open(copy.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(descriptor)

        var opened: AudioFileID?
        guard AudioFileOpenURL(copy as CFURL, .readPermission, fileType, &opened) == noErr,
              let source = opened else { return false }
        defer { AudioFileClose(source) }
        var format = AudioStreamBasicDescription(), formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioFileGetProperty(source, kAudioFilePropertyDataFormat, &formatSize, &format) == noErr else { return false }

        let rebuilt = rebuildURL(for: recording)
        var created: AudioFileID?
        try check(AudioFileCreateWithURL(rebuilt as CFURL, kAudioFileM4AType, &format, .eraseFile, &created))
        guard let destination = created else { throw RecordingSafetyCopyError.notConverted }
        let packets: Int64
        do {
            try copyCookie(from: source, to: destination)
            packets = try copyPackets(from: source, to: destination)
        } catch {
            AudioFileClose(destination)
            throw error
        }
        // Closing writes the index that makes the .m4a playable.
        try check(AudioFileClose(destination))
        guard packets > 0 else {
            try? FileManager.default.removeItem(at: rebuilt)
            return false
        }
        try durability.protect(rebuilt, as: .unsent)
        try durability.synchronizeFile(at: rebuilt)
        guard rename(rebuilt.path, recording.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try durability.synchronizeDirectory(at: recording.deletingLastPathComponent())
        return true
        #else
        return false // Apple Watch records without a safety copy.
        #endif
    }

    #if canImport(AudioToolbox)
    private static func copyCookie(from source: AudioFileID, to destination: AudioFileID) throws {
        var size: UInt32 = 0
        guard AudioFileGetPropertyInfo(source, kAudioFilePropertyMagicCookieData, &size, nil) == noErr, size > 0 else { return }
        var cookie = [UInt8](repeating: 0, count: Int(size))
        try check(AudioFileGetProperty(source, kAudioFilePropertyMagicCookieData, &size, &cookie))
        try check(AudioFileSetProperty(destination, kAudioFilePropertyMagicCookieData, size, &cookie))
    }

    private static func copyPackets(from source: AudioFileID, to destination: AudioFileID) throws -> Int64 {
        let batch: UInt32 = 64, capacity: UInt32 = 64 * 2_048
        var data = [UInt8](repeating: 0, count: Int(capacity))
        var descriptions = [AudioStreamPacketDescription](repeating: .init(), count: Int(batch))
        var packet: Int64 = 0
        while true {
            var bytes = capacity, count = batch
            // A kill can cut the last packet short. Everything before it is still good.
            let status = AudioFileReadPacketData(source, false, &bytes, &descriptions, packet, &count, &data)
            guard count > 0 else { return packet }
            try check(AudioFileWritePackets(destination, false, bytes, descriptions, packet, &count, data))
            packet += Int64(count)
            if status != noErr { return packet }
        }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw RecordingSafetyCopyError.notConverted }
    }
    #endif
}

enum RecordingSafetyCopyError: Error { case notConverted }

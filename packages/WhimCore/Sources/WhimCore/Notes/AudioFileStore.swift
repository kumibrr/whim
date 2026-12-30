import Foundation
import AVFoundation
import Darwin

public struct FinalizedAudio: Sendable {
    public let url: URL
    public let duration: TimeInterval
    public let createdAt: Date
}

public struct PartialAudio: Sendable {
    public let url: URL
    public let duration: TimeInterval
}

/// A file-descriptor lease survives actor suspension and is released on process exit.
public final class AudioFileOwnership: @unchecked Sendable {
    private let descriptor: Int32?
    public init() { descriptor = nil }
    fileprivate init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { if let descriptor { _ = flock(descriptor, LOCK_UN); close(descriptor) } }
}

public protocol AudioFileManaging: Sendable {
    func claimOwnership(noteID: NoteID) throws -> AudioFileOwnership?
    func deleteTemporary(sessionID: RecordingSessionID) throws
    func audioError(at url: URL) -> LocalAudioError?
    func durableNoteIDs() throws -> [NoteID]
    func durableAudio(noteID: NoteID) throws -> FinalizedAudio?
    func audioURL(for noteID: NoteID) -> URL
    func temporaryURL(for sessionID: RecordingSessionID) throws -> URL
    func finalize(sessionID: RecordingSessionID, noteID: NoteID) throws -> FinalizedAudio
    func makeDeliveredProtectionStrict(noteID: NoteID) throws
    func delete(noteID: NoteID) throws
    func playablePartial(sessionID: RecordingSessionID) throws -> PartialAudio?
    /// Copies a Note's audio under a readable name for sharing. The original is not touched.
    func shareableCopy(noteID: NoteID, fileName: String) throws -> URL
    func removeSharedCopies(before date: Date) throws
}

public extension AudioFileManaging {
    func claimOwnership(noteID: NoteID) throws -> AudioFileOwnership? { AudioFileOwnership() }
    func shareableCopy(noteID: NoteID, fileName: String) throws -> URL { throw CocoaError(.featureUnsupported) }
    func removeSharedCopies(before date: Date) throws {}
}

struct ReadableAudioVersion: Codable, Equatable, Sendable {
    private let validationSchema: UInt8
    private let device: dev_t
    private let inode: ino_t
    private let size: off_t
    private let modifiedSeconds: Int
    private let modifiedNanoseconds: Int
    private let changedSeconds: Int
    private let changedNanoseconds: Int

    func matchesStoredValidation(_ value: Data?, decoder: JSONDecoder = JSONDecoder()) -> Bool {
        guard let value else { return false }
        return (try? decoder.decode(Self.self, from: value)) == self
    }

    static func read(at url: URL) -> Self? {
        guard url.isFileURL else { return nil }
        // Opening the file also checks access when its protection class changes.
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG else { return nil }
        return Self(validationSchema: 1, device: attributes.st_dev, inode: attributes.st_ino, size: attributes.st_size,
            modifiedSeconds: attributes.st_mtimespec.tv_sec, modifiedNanoseconds: attributes.st_mtimespec.tv_nsec,
            changedSeconds: attributes.st_ctimespec.tv_sec, changedNanoseconds: attributes.st_ctimespec.tv_nsec)
    }
}

public struct AudioFileStore: AudioFileManaging {
    private let root: URL
    private let durability: any FileDurability
    private let closeWriter: @Sendable (RecordingSessionID) throws -> Void

    /// The recording adapter must close its active writer synchronously in this callback.
    public init(root: URL, durability: any FileDurability = SystemFileDurability(),
                closeWriter: @escaping @Sendable (RecordingSessionID) throws -> Void) throws {
        self.root = root
        self.durability = durability
        self.closeWriter = closeWriter
        for name in ["Notes", "RecordingSessions", "Ownership"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
            try durability.protect(root.appendingPathComponent(name), as: .unsent)
        }
    }

    public func claimOwnership(noteID: NoteID) throws -> AudioFileOwnership? {
        let url = root.appendingPathComponent("Ownership").appendingPathComponent(noteID.rawValue.uuidString)
        let descriptor = open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(descriptor)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        // Never unlink lock files: doing so would allow two owners on different inodes.
        return AudioFileOwnership(descriptor: descriptor)
    }

    public func temporaryURL(for sessionID: RecordingSessionID) throws -> URL {
        root.appendingPathComponent("RecordingSessions").appendingPathComponent(sessionID.rawValue.uuidString + ".m4a")
    }

    public func finalize(sessionID: RecordingSessionID, noteID: NoteID) throws -> FinalizedAudio {
        let temporary = try temporaryURL(for: sessionID)
        try closeWriter(sessionID)
        let audio = try AVAudioFile(forReading: temporary)
        let duration = Double(audio.length) / audio.processingFormat.sampleRate
        try durability.synchronizeFile(at: temporary)
        let destination = audioURL(for: noteID)
        try FileManager.default.moveItem(at: temporary, to: destination)
        try durability.protect(destination, as: .unsent)
        try durability.synchronizeDirectory(at: destination.deletingLastPathComponent())
        return FinalizedAudio(url: destination, duration: duration, createdAt: try destination.resourceValues(forKeys: [.creationDateKey]).creationDate ?? Date())
    }

    public func audioURL(for noteID: NoteID) -> URL {
        root.appendingPathComponent("Notes").appendingPathComponent(noteID.rawValue.uuidString + ".m4a")
    }

    public func audioError(at url: URL) -> LocalAudioError? {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        do {
            let file = try AVAudioFile(forReading: url)
            guard file.length > 0 else { return .unreadable }
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_096)!
            while file.framePosition < file.length {
                try file.read(into: buffer)
                guard buffer.frameLength > 0 else { return .unreadable }
            }
            return nil
        } catch { return .unreadable }
    }

    public func durableNoteIDs() throws -> [NoteID] {
        try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Notes"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "m4a" }
            .compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent).map { NoteID(rawValue: $0) } }
    }

    public func durableAudio(noteID: NoteID) throws -> FinalizedAudio? {
        let url = audioURL(for: noteID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { return nil }
        try durability.synchronizeFile(at: url)
        try durability.protect(url, as: .unsent)
        try durability.synchronizeDirectory(at: url.deletingLastPathComponent())
        return FinalizedAudio(url: url, duration: Double(file.length) / file.processingFormat.sampleRate,
            createdAt: try url.resourceValues(forKeys: [.creationDateKey]).creationDate ?? Date())
    }

    public func finalize(_ recording: FinalizedRecording, in store: any WhimStore) async throws -> Note {
        do {
            let audio = try finalize(sessionID: recording.recordingSessionID, noteID: recording.id)
            return try await store.saveFinalized(FinalizedRecording(id: recording.id, recordingSessionID: recording.recordingSessionID,
                title: recording.title, titleSource: recording.titleSource, createdAt: recording.createdAt, duration: audio.duration,
                source: recording.source, captureOutcome: recording.captureOutcome, requiresReview: recording.requiresReview, audioURL: audio.url))
        } catch {
            let localError: LocalAudioError = (error as? POSIXError)?.code == .ENOSPC ? .storageFull : .durabilityFailure
            // If SQLite also has no space, preserve the original failure and leave the session for recovery.
            try? await store.recordSessionError(localError, sessionID: recording.recordingSessionID)
            throw error
        }
    }

    public func makeDeliveredProtectionStrict(noteID: NoteID) throws {
        try durability.protect(audioURL(for: noteID), as: .delivered)
    }
    public func delete(noteID: NoteID) throws {
        let url = audioURL(for: noteID)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try? FileManager.default.removeItem(at: shared.appendingPathComponent(noteID.rawValue.uuidString))
        try durability.synchronizeDirectory(at: url.deletingLastPathComponent())
    }

    private var shared: URL { root.appendingPathComponent("Shared") }

    public func shareableCopy(noteID: NoteID, fileName: String) throws -> URL {
        // The share sheet does not say when it is done, so older copies go when the next one is made.
        try? removeSharedCopies(before: Date(timeIntervalSinceNow: -3_600))
        let directory = shared.appendingPathComponent(noteID.rawValue.uuidString).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copy = directory.appendingPathComponent(fileName)
        try FileManager.default.copyItem(at: audioURL(for: noteID), to: copy)
        return copy
    }

    public func removeSharedCopies(before date: Date) throws {
        guard FileManager.default.fileExists(atPath: shared.path) else { return }
        for note in try FileManager.default.contentsOfDirectory(at: shared, includingPropertiesForKeys: [.contentModificationDateKey])
        where try note.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast < date {
            try FileManager.default.removeItem(at: note)
        }
    }

    public func deleteTemporary(sessionID: RecordingSessionID) throws {
        let url = try temporaryURL(for: sessionID)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try durability.synchronizeDirectory(at: url.deletingLastPathComponent())
    }
    public func playablePartial(sessionID: RecordingSessionID) throws -> PartialAudio? {
        let url = try temporaryURL(for: sessionID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0 else { return nil }
        return PartialAudio(url: url, duration: Double(file.length) / file.processingFormat.sampleRate)
    }
}

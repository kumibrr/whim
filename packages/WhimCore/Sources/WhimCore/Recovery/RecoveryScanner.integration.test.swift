import AVFoundation
import Foundation
import GRDB
import Synchronization
import XCTest
@testable import WhimCore

final class RecoveryTests: XCTestCase {
    func testRecoveryDoesNotReadDeliveryHistory() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        let recording = try h.recording()
        try writeAudioFixture(to: files.temporaryURL(for: recording.recordingSessionID))
        let note = try await files.finalize(recording, in: h.store)

        let attemptReads = Mutex(0)
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            db.trace { event in
                if event.description.hasPrefix("SELECT"), event.description.contains("FROM attempts") {
                    attemptReads.withLock { $0 += 1 }
                }
            }
        }
        let store = try SQLiteWhimStore(database: DatabaseQueue(path: h.databaseURL.path, configuration: configuration), now: { Date() })
        let scanner = RecoveryScanner(store: store, files: files)
        let inventory = try await scanner.inventory()
        XCTAssertEqual(inventory.notes, [note.id])
        XCTAssertEqual(inventory.durable, [note.id])
        XCTAssertEqual(attemptReads.withLock { $0 }, 0)

        try await scanner.scan(inventory)
        XCTAssertEqual(attemptReads.withLock { $0 }, 0)
    }

    func testRecoveryReusesPersistedValidationUntilAudioChanges() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        let recording = try h.recording()
        try writeAudioFixture(to: files.temporaryURL(for: recording.recordingSessionID))
        let note = try await files.finalize(recording, in: h.store)

        let initialFiles = CountingAudioValidationFiles(base: files)
        try await RecoveryScanner(store: h.store, files: initialFiles).scan()
        XCTAssertEqual(initialFiles.validationCount, 1)

        let reopened: any WhimStore = try SQLiteWhimStore.open(at: h.databaseURL)
        let reopenedFiles = CountingAudioValidationFiles(base: files)
        try await RecoveryScanner(store: reopened, files: reopenedFiles).scan()
        XCTAssertEqual(reopenedFiles.validationCount, 0, "An unchanged recording does not need another full decode")

        let url = files.audioURL(for: note.id)
        let original = try Data(contentsOf: url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let writer = try FileHandle(forWritingTo: url)
        try writer.write(contentsOf: Data(repeating: 0, count: original.count))
        try writer.close()
        let modified = try XCTUnwrap(attributes[.modificationDate] as? Date)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)

        try await RecoveryScanner(store: reopened, files: reopenedFiles).scan()
        let changed = try await reopened.note(id: note.id)
        XCTAssertEqual(reopenedFiles.validationCount, 1)
        XCTAssertEqual(changed?.localError, .unreadable)
    }

    func testFrozenInventoryDoesNotRecoverLaterSessionsOrDiscardedCandidates() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        let discarded = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await h.store.saveRecordingSession(discarded)
        try writeAudioFixture(to: files.temporaryURL(for: discarded.id))
        let scanner = RecoveryScanner(store: h.store, files: files)
        let inventory = try await scanner.inventory()
        try files.deleteTemporary(sessionID: discarded.id)
        try await h.store.discardRecordingSession(sessionID: discarded.id)
        let later = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await h.store.saveRecordingSession(later)
        try writeAudioFixture(to: files.temporaryURL(for: later.id))
        try await scanner.scan(inventory)
        let notes = try await h.store.listNotes(filter: .all)
        XCTAssertTrue(notes.isEmpty, "Neither a discarded candidate nor a later live session is recovery work")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try files.temporaryURL(for: later.id).path))
    }

    // Break: one corrupt durable orphan aborts startup and prevents other sessions from recovering.
    func testCorruptDurableOrphanBecomesVisibleAndDoesNotAbortRecovery() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        let corruptID = NoteID()
        try Data("not an audio container".utf8).write(to: files.audioURL(for: corruptID))
        let playable = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await h.store.saveRecordingSession(playable)
        try writeAudioFixture(to: files.temporaryURL(for: playable.id))

        let scanner = RecoveryScanner(store: h.store, files: files)
        try await scanner.scan()
        try await scanner.scan()

        let corrupt = try await h.store.note(id: corruptID)
        let recovered = try await h.store.note(id: playable.noteID)
        XCTAssertEqual(corrupt?.localError, .unreadable)
        XCTAssertEqual(corrupt?.requiresReview, true)
        XCTAssertEqual(recovered?.captureOutcome, .recovered)
    }

    // Break: missing and empty unfinished audio vanish from the timeline without a deletable error.
    func testMissingAndEmptyTemporarySessionsRemainVisibleUntilDelete() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        let missing = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        let empty = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await h.store.saveRecordingSession(missing)
        try await h.store.saveRecordingSession(empty)
        _ = FileManager.default.createFile(atPath: try files.temporaryURL(for: empty.id).path, contents: Data())

        let scanner = RecoveryScanner(store: h.store, files: files)
        try await scanner.scan()
        try await scanner.scan()

        let missingNote = try await h.store.note(id: missing.noteID)
        let emptyNote = try await h.store.note(id: empty.noteID)
        let failed = try await h.store.listNotes(filter: .failed)
        XCTAssertEqual(missingNote?.localError, .missing)
        XCTAssertEqual(emptyNote?.localError, .unreadable)
        XCTAssertEqual(failed.count, 2)
    }

    // Break: a file left after tombstoning is recovered again, or Delete leaves unreadable audio behind.
    func testTombstonedDurableFileIsRemovedWithoutResurrection() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        let recording = try h.recording()
        try writeAudioFixture(to: files.temporaryURL(for: recording.recordingSessionID))
        let note = try await files.finalize(recording, in: h.store)
        try await h.store.delete(noteID: note.id)
        let reopened: any WhimStore = try SQLiteWhimStore.open(at: h.databaseURL)
        try await RecoveryScanner(store: reopened, files: files).scan()
        try await RecoveryScanner(store: reopened, files: files).scan()
        let rows = try await reopened.listNotes(filter: .all)
        XCTAssertTrue(rows.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: note.audioURL.path))
    }

    // Break: a database Note points at missing or corrupt audio while still appearing playable.
    func testMissingAndCorruptFinalizedAudioRemainVisibleAcrossRescans() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        var ids: [NoteID] = []
        for error in [LocalAudioError.missing, .unreadable] {
            let recording = try h.recording()
            try writeAudioFixture(to: files.temporaryURL(for: recording.recordingSessionID))
            let note = try await files.finalize(recording, in: h.store)
            ids.append(note.id)
            if error == .missing { try FileManager.default.removeItem(at: note.audioURL) }
            else { try Data([1, 2, 3]).write(to: note.audioURL) }
        }
        let reopened: any WhimStore = try SQLiteWhimStore.open(at: h.databaseURL)
        let scanner = RecoveryScanner(store: reopened, files: files)
        try await scanner.scan()
        try await scanner.scan()
        let missing = try await reopened.note(id: ids[0])
        let corrupt = try await reopened.note(id: ids[1])
        let rows = try await reopened.listNotes(filter: .failed)
        XCTAssertEqual(missing?.localError, .missing)
        XCTAssertEqual(corrupt?.localError, .unreadable)
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy { !$0.hasLocalAudio })
        XCTAssertFalse(missing!.isDeliveryEligible)
    }

    // Break: audio moved before the metadata transaction is lost or recovered under a different ID.
    func testDurableOrphansReconcileByFilenameWithAndWithoutSession() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        let known = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(timeIntervalSince1970: 100), source: .appleWatch)
        let orphan = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await h.store.saveRecordingSession(known)
        for session in [known, orphan] {
            try writeAudioFixture(to: files.temporaryURL(for: session.id))
            _ = try files.finalize(sessionID: session.id, noteID: session.noteID)
        }
        let reopened: any WhimStore = try SQLiteWhimStore.open(at: h.databaseURL)
        try await RecoveryScanner(store: reopened, files: files).scan()
        try await RecoveryScanner(store: reopened, files: files).scan()
        let rows = try await reopened.listNotes(filter: .all)
        let preserved = try await reopened.note(id: known.noteID)
        XCTAssertEqual(Set(rows.map(\.id)), Set([known.noteID, orphan.noteID]))
        XCTAssertTrue(rows.allSatisfy(\.requiresReview))
        XCTAssertEqual(preserved?.createdAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(preserved?.source, .appleWatch)
    }

    // Break: iOS closes the app during capture and the unfinished .m4a takes the whole recording with it.
    func testRecordingCutOffByAKillIsRecoveredFromItsSafetyCopy() async throws {
        for truncatedBytes in [0, 100] {
            let h = try PersistenceHarness()
            defer { h.remove() }
            let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
            let session = try await cutOffSession(h, files, truncatedBytes: truncatedBytes)
            let scanner = RecoveryScanner(store: h.store, files: files)
            try await scanner.scan()
            try await scanner.scan()
            try await assertRecoveredOnce(session, h, files)
        }
    }

    // Break: a kill during recovery loses the recording, duplicates it, or leaves its copy behind.
    func testRecoveryCanBeCutOffAtAnyStep() async throws {
        for step in ["rebuilding", "rebuilt", "moved", "saved"] {
            let h = try PersistenceHarness()
            defer { h.remove() }
            let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
            let session = try await cutOffSession(h, files)
            let recording = try files.temporaryURL(for: session.id)
            let copy = recording.deletingPathExtension().appendingPathExtension("aac"), copied = try Data(contentsOf: copy)
            if step == "rebuilding" {
                try Data("half".utf8).write(to: recording.deletingPathExtension().appendingPathExtension("recovering"))
            } else {
                _ = try files.playablePartial(sessionID: session.id)
                if step == "moved" { _ = try files.finalize(sessionID: session.id, noteID: session.noteID) }
                if step == "saved" {
                    try await RecoveryScanner(store: h.store, files: files).scan()
                    try copied.write(to: copy)
                }
            }
            try await RecoveryScanner(store: h.store, files: files).scan()
            try await assertRecoveredOnce(session, h, files, step)
        }
    }

    // Break: a full disk during recovery turns a recoverable recording into a permanent error.
    func testRecoveryThatCannotWriteIsTriedAgain() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        let session = try await cutOffSession(h, files)
        let obstacle = try files.temporaryURL(for: session.id).deletingPathExtension().appendingPathExtension("recovering")
        try FileManager.default.createDirectory(at: obstacle, withIntermediateDirectories: false)
        let scanner = RecoveryScanner(store: h.store, files: files)
        try await scanner.scan()
        let early = try await h.store.note(id: session.noteID)
        XCTAssertNil(early)
        try FileManager.default.removeItem(at: obstacle)
        try await scanner.scan()
        try await assertRecoveredOnce(session, h, files)
    }

    private func cutOffSession(_ h: PersistenceHarness, _ files: AudioFileStore,
                               truncatedBytes: Int = 0) async throws -> RecordingSession {
        let session = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await h.store.saveRecordingSession(session)
        let recording = try files.temporaryURL(for: session.id)
        try Data("an .m4a without its closing step".utf8).write(to: recording)
        let copy = recording.deletingPathExtension().appendingPathExtension("aac")
        try writeTone(seconds: 5, toADTS: copy)
        let data = try Data(contentsOf: copy)
        try data.dropLast(truncatedBytes).write(to: copy)
        return session
    }

    private func writeTone(seconds: Int, toADTS url: URL) throws {
        var settings = RecordingEncoding.settings
        settings[AVAudioFileTypeKey] = kAudioFileAAC_ADTSType
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        for index in 0..<16_000 { buffer.floatChannelData![0][index] = Float(0.5 * sin(2 * .pi * 440 * Double(index) / 16_000)) }
        for _ in 0..<seconds { try file.write(from: buffer) }
    }

    private func assertRecoveredOnce(_ session: RecordingSession, _ h: PersistenceHarness, _ files: AudioFileStore,
                                     _ message: String = "", line: UInt = #line) async throws {
        let rows = try await h.store.listNotes(filter: .all)
        let saved = try await h.store.note(id: session.noteID)
        let sessions = try await h.store.recordingSessions()
        XCTAssertEqual(rows.map(\.id), [session.noteID], message, line: line)
        let note = try XCTUnwrap(saved, message, line: line)
        XCTAssertNil(note.localError, message, line: line)
        XCTAssertEqual(note.captureOutcome, .recovered, message, line: line)
        XCTAssertTrue(note.requiresReview, message, line: line)
        XCTAssertEqual(note.duration, 5, accuracy: 0.3, message, line: line)
        XCTAssertNil(files.audioError(at: files.audioURL(for: note.id)), message, line: line)
        let audio = try AVAudioFile(forReading: files.audioURL(for: note.id))
        XCTAssertEqual(audio.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC, message, line: line)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 64_000))
        try audio.read(into: buffer)
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        XCTAssertGreaterThan(samples.map(abs).max() ?? 0, 0.3, message, line: line)
        XCTAssertTrue(sessions.isEmpty, message, line: line)
        let left = try FileManager.default.contentsOfDirectory(atPath: files.temporaryURL(for: session.id).deletingLastPathComponent().path)
        XCTAssertEqual(left, [], message, line: line)
    }

    // Break: an unreadable temporary file aborts startup or disappears without a visible error.
    func testUnreadableTemporaryRemnantIsVisibleUntilDelete() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let session = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await h.store.saveRecordingSession(session)
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        try Data("not an audio container".utf8).write(to: files.temporaryURL(for: session.id))
        let scanner = RecoveryScanner(store: h.store, files: files)
        try await scanner.scan()
        try await scanner.scan()
        let note = try await h.store.note(id: session.noteID)
        let rows = try await h.store.listNotes(filter: .all)
        XCTAssertEqual(note?.localError, .unreadable)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .failed)
        XCTAssertEqual(rows.first?.hasLocalAudio, false)
        do { try await h.store.send(noteID: session.noteID); XCTFail("Unreadable recording sent") }
        catch WhimStoreError.notEligible { }
        try await h.store.delete(noteID: session.noteID)
        try await scanner.scan()
        let deleted = try await h.store.listNotes(filter: .all)
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try files.temporaryURL(for: session.id).path))
    }

    // Break: recovering playable audio silently schedules delivery before explicit Send.
    func testExplicitSendIsRequiredBeforeRecoveredDeliveryCanStart() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let session = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await h.store.saveRecordingSession(session)
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        try writeAudioFixture(to: files.temporaryURL(for: session.id))
        try await RecoveryScanner(store: h.store, files: files).scan()
        let revision = ConfigurationRevision(id: ConfigurationRevisionID(), changedAt: Date(), endpoint: SanitizedEndpoint(scheme: "https", host: "example.com", path: "/"))
        try await h.store.saveConfigurationRevision(revision)
        let before = try await h.store.configurationRevision(for: session.noteID)
        XCTAssertNil(before)
        let attempt = Attempt(noteID: session.noteID, configurationRevisionID: revision.id, device: .iphone, endpoint: revision.endpoint, startedAt: Date())
        do { _ = try await h.store.apply(.attemptStarted(attempt), to: session.noteID); XCTFail("Recovery started Delivery") }
        catch WhimStoreError.notEligible { }
        try await h.store.send(noteID: session.noteID)
        let reopened: any WhimStore = try SQLiteWhimStore.open(at: h.databaseURL)
        let after = try await reopened.configurationRevision(for: session.noteID)
        let sent = try await reopened.note(id: session.noteID)
        XCTAssertEqual(after?.id, revision.id)
        XCTAssertFalse(sent!.requiresReview)
        XCTAssertTrue(sent!.isDeliveryEligible)
    }

    // Break: restart loses a playable Recording Session or recovers it more than once.
    func testPlayableTemporarySessionRecoversOnceAndWaitsForReview() async throws {
        let h = try PersistenceHarness()
        defer { h.remove() }
        let session = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(timeIntervalSince1970: 100), source: .appleWatch)
        try await h.store.saveRecordingSession(session)
        let files = try AudioFileStore(root: h.root, closeWriter: { _ in })
        try writeAudioFixture(to: files.temporaryURL(for: session.id))
        let reopened: any WhimStore = try SQLiteWhimStore.open(at: h.databaseURL)
        let scanner = RecoveryScanner(store: reopened, files: files)
        try await scanner.scan()
        try await scanner.scan()
        let rows = try await reopened.listNotes(filter: .all)
        let note = try await reopened.note(id: session.noteID)
        let sessions = try await reopened.recordingSessions()
        XCTAssertEqual(rows.map(\.id), [session.noteID])
        XCTAssertEqual(note?.title, "Recovered recording")
        XCTAssertEqual(note?.titleSource, .recovered)
        XCTAssertEqual(note?.captureOutcome, .recovered)
        XCTAssertEqual(note?.source, .appleWatch)
        XCTAssertTrue(note!.requiresReview)
        XCTAssertFalse(note!.isDeliveryEligible)
        XCTAssertTrue(sessions.isEmpty)
    }
}

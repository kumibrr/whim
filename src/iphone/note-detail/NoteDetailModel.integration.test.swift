import XCTest
import WhimCore
@testable import WhimIPhone

@MainActor final class NoteDetailModelIntegrationTests: XCTestCase {
    func testOpeningFromHistoryShowsItsSummaryWhileDetailIsLoading() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID()
        let url = harness.files.audioURL(for: id)
        try writeAudioFixture(to: url)
        _ = try await harness.store.saveFinalized(FinalizedRecording(id: id, recordingSessionID: RecordingSessionID(),
            title: "Saved Note", titleSource: .timestamp, createdAt: Date(), duration: 1, source: .iphone,
            captureOutcome: .completed, requiresReview: false, audioURL: url))
        let entered = expectation(description: "Detail read is waiting")
        let gate = AsyncStream<Void>.makeStream()
        let client = DeferredRecordingEventsClient(base: harness.makeService(permissions: GrantedPermissions()), beforeNoteRead: {
            entered.fulfill()
            for await _ in gate.stream {}
        })
        defer { gate.continuation.finish(); client.cancel() }
        let root = IPhoneModel(client: client)
        await root.start()
        defer { root.stop() }
        let summary = try XCTUnwrap(root.notes.first(where: { $0.id == id }))
        let model = root.makeNoteDetail(id)
        let opening = Task { await model.refresh() }
        await fulfillment(of: [entered], timeout: 1)

        XCTAssertEqual(model.preview, summary)
        XCTAssertNil(model.note, "Playback actions must wait for the real detail")
        try await harness.store.updateTitle(noteID: id, title: "Current title", source: .timestamp)
        gate.continuation.finish()
        await opening.value

        XCTAssertNil(model.preview)
        XCTAssertEqual(model.note?.title, "Current title")
        XCTAssertEqual(model.note?.hasLocalAudio, true)
    }

    // Break: sharing sends other audio, reveals the internal file name, or changes the Note or its file.
    func testSharedAudioIsANamedCopyOfTheOriginal() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID(), original = harness.files.audioURL(for: id)
        try writeAudioFixture(to: original)
        _ = try await harness.store.saveFinalized(FinalizedRecording(id: id, recordingSessionID: RecordingSessionID(),
            title: "Crème/Brûlée", titleSource: .timestamp, createdAt: Date(), duration: 1, source: .iphone,
            captureOutcome: .completed, requiresReview: false, audioURL: original))
        let service = harness.makeService(permissions: GrantedPermissions())
        let model = NoteDetailModel(client: service, noteID: id)
        XCTAssertNil(model.sharedAudio, "Nothing to share before the Note is loaded")
        await model.refresh()
        let before = model.note, bytes = try Data(contentsOf: original)
        let audio = try XCTUnwrap(model.sharedAudio)
        let file = try await audio.file()
        XCTAssertEqual(file.lastPathComponent, "Crème-Brûlée.m4a")
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        await model.refresh()
        XCTAssertEqual(model.note, before)

        // A recent copy may still be in use, one from an earlier launch cannot be.
        let second = try await audio.file()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        _ = try await harness.makeService(permissions: GrantedPermissions()).note(id: id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        let last = try await audio.file()
        await model.delete()
        XCTAssertFalse(FileManager.default.fileExists(atPath: last.path))
        do { _ = try await audio.file(); XCTFail("The Note is gone") } catch {}
    }

    func testOpeningNotePublishesDetailsBeforePlayerSnapshotFinishes() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = GatedPlayback()
        let service = harness.makeService(playback: playback, permissions: GrantedPermissions())
        _ = try await service.startRecording(source: .iphone)
        let saved = try await service.stopRecording()
        let note = try XCTUnwrap(saved)
        let model = NoteDetailModel(client: service, noteID: note.id)

        await playback.arm()
        let opening = Task { await model.refresh() }
        await playback.waitForSnapshot(1)
        XCTAssertEqual(model.note?.title, note.title)
        XCTAssertEqual(model.note?.hasLocalAudio, true)
        await playback.release(1)
        await opening.value
    }

    func testTitleAndDeletionUpdateWhileTheOpeningPlayerSnapshotIsHeld() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = GatedPlayback()
        let service = harness.makeService(playback: playback, permissions: GrantedPermissions())
        _ = try await service.startRecording(source: .iphone)
        let saved = try await service.stopRecording()
        let id = try XCTUnwrap(saved).id
        let client = DeferredRecordingEventsClient(base: service)
        client.holdEvents()
        defer { client.cancel() }
        let model = NoteDetailModel(client: client, noteID: id)
        await playback.arm()
        let observer = Task { await model.observe() }
        await playback.waitForSnapshot(1)

        try await harness.store.updateTitle(noteID: id, title: "A newer title", source: .timestamp)
        let stored = try await harness.store.note(id: id)
        client.emit(.init(sequence: 1, type: .noteChanged, note: NoteProjection(note: try XCTUnwrap(stored))))
        for _ in 0..<100 where model.note?.title != "A newer title" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.note?.title, "A newer title")

        try await harness.store.delete(noteID: id)
        client.emit(.init(sequence: 2, type: .noteDeleted, noteID: id.rawValue.uuidString))
        for _ in 0..<100 where model.note != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(model.note)

        observer.cancel()
        await playback.release(1)
        await observer.value
        XCTAssertFalse(model.isPlaying)
    }

    func testPlayUsesConfirmedPlaybackWithoutRereadingNote() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let service = harness.makeService(playback: GatedPlayback(), permissions: GrantedPermissions())
        _ = try await service.startRecording(source: .iphone)
        let saved = try await service.stopRecording()
        let id = try XCTUnwrap(saved).id
        let client = DeferredRecordingEventsClient(base: service)
        defer { client.cancel() }
        let model = NoteDetailModel(client: client, noteID: id)
        await model.refresh()
        let reads = client.noteDetailReadCount

        await model.play()

        XCTAssertTrue(model.isPlaying)
        XCTAssertEqual(model.playback?.noteID, id.rawValue.uuidString.lowercased())
        XCTAssertEqual(client.noteDetailReadCount, reads)
    }

    func testObserverReadsOnlyForItsNoteAndReconcilesASequenceGap() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let service = harness.makeService(permissions: GrantedPermissions())
        _ = try await service.startRecording(source: .iphone)
        let saved = try await service.stopRecording()
        let id = try XCTUnwrap(saved).id
        let client = DeferredRecordingEventsClient(base: service)
        client.holdEvents()
        defer { client.cancel() }
        let model = NoteDetailModel(client: client, noteID: id)
        let observer = Task { await model.observe() }
        defer { observer.cancel() }
        for _ in 0..<100 where model.note == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(model.note)
        XCTAssertEqual(client.noteDetailReadCount, 1)

        try await harness.store.updateTitle(noteID: id, title: "Updated detail", source: .timestamp)
        let stored = try await harness.store.note(id: id)
        let changed = NoteProjection(note: try XCTUnwrap(stored))
        client.emit(.init(sequence: 1, type: .noteDeleted, noteID: UUID().uuidString))
        client.emit(.init(sequence: 2, type: .noteChanged, note: changed))
        for _ in 0..<100 where model.note?.title != "Updated detail" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.note?.title, "Updated detail")
        XCTAssertEqual(client.noteDetailReadCount, 2)

        try await harness.store.updateTitle(noteID: id, title: "Missed update", source: .timestamp)
        client.emit(.init(sequence: 4, type: .settingsChanged))
        for _ in 0..<100 where model.note?.title != "Missed update" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.note?.title, "Missed update")
        XCTAssertEqual(client.noteDetailReadCount, 3)
        let durable = try await service.note(id: id)
        XCTAssertEqual(model.note, durable)

        try await service.delete(noteID: id)
        client.emit(.init(sequence: 5, type: .noteDeleted, noteID: id.rawValue.uuidString))
        for _ in 0..<100 where model.note != nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(model.note)
        XCTAssertEqual(client.noteDetailReadCount, 4)
    }

    func testPlaybackSamplingDoesNotReadNoteDetails() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = FacadePlayback()
        let service = harness.makeService(playback: playback, permissions: GrantedPermissions())
        _ = try await service.startRecording(source: .iphone)
        let saved = try await service.stopRecording()
        let id = try XCTUnwrap(saved).id
        let client = DeferredRecordingEventsClient(base: service)
        defer { client.cancel() }
        let model = NoteDetailModel(client: client, noteID: id)
        await model.refresh()
        await model.play()
        XCTAssertTrue(model.isPlaying)
        let reads = client.noteDetailReadCount

        await playback.stop()
        await model.refreshPlayback()
        XCTAssertFalse(model.isPlaying)
        XCTAssertNil(model.playback)
        XCTAssertEqual(client.noteDetailReadCount, reads)
    }

    func testPlaybackAndDeletionUseCanonicalNote() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService(playback: FacadePlayback(), permissions: GrantedPermissions())
        _ = try await client.startRecording(source: .iphone)
        let saved = try await client.stopRecording()
        let note = try XCTUnwrap(saved)
        let model = NoteDetailModel(client: client, noteID: note.id)
        await model.refresh()
        XCTAssertEqual(model.note?.id, note.id.rawValue.uuidString.lowercased())
        await model.play()
        XCTAssertTrue(model.isPlaying)
        try await client.delete(noteID: note.id)
        await model.refresh()
        XCTAssertNil(model.note)
        XCTAssertFalse(model.isPlaying)
    }
    func testDelayedDetailLookupCannotRestoreDeletedNote() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = GatedPlayback()
        let client = harness.makeService(playback: playback, permissions: GrantedPermissions())
        _ = try await client.startRecording(source: .iphone)
        let saved = try await client.stopRecording()
        let id = try XCTUnwrap(saved).id
        let model = NoteDetailModel(client: client, noteID: id)
        await playback.arm()
        let old = Task { await model.refresh() }
        await playback.waitForSnapshot(1)
        try await client.delete(noteID: id)
        await model.refresh()
        await playback.release(1)
        await old.value
        XCTAssertNil(model.note)
        XCTAssertFalse(model.isPlaying)
    }
    func testMissingAudioRemovesPlaybackAvailability() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService(playback: FacadePlayback(), permissions: GrantedPermissions())
        _ = try await client.startRecording(source: .iphone)
        let saved = try await client.stopRecording()
        let id = try XCTUnwrap(saved).id
        let model = NoteDetailModel(client: client, noteID: id)
        await model.refresh(); await model.play()
        try harness.files.delete(noteID: id)
        await model.refresh()
        XCTAssertEqual(model.note?.hasLocalAudio, false)
        XCTAssertNil(model.sharedAudio, "There is nothing left to share")
        XCTAssertFalse(model.isPlaying)
    }

}

@MainActor final class NoteDetailCardIntegrationTests: XCTestCase {
    func testOpeningHistoryNoteShowsItsExistingWaveformWithoutAnotherRequest() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let waveform = DetailWaveform()
        let client = harness.makeService(permissions: GrantedPermissions(), waveform: waveform)
        let history = IPhoneModel(client: client)
        await history.start()
        defer { history.stop() }
        await history.startRecording()
        await history.stopRecording()
        let id = try XCTUnwrap(history.notes.first?.id)
        await history.loadWaveform(id)
        let existing = try XCTUnwrap(history.waveforms[id])

        let detail = history.makeNoteDetail(id)
        await detail.refresh()
        XCTAssertEqual(detail.waveform, existing)
        await detail.loadWaveform()
        let loads = await waveform.loads
        XCTAssertEqual(loads, 1)

        try harness.files.delete(noteID: id)
        let openedAfterRemoval = history.makeNoteDetail(id)
        await openedAfterRemoval.refresh()
        XCTAssertEqual(openedAfterRemoval.note?.hasLocalAudio, false)
        XCTAssertNil(openedAfterRemoval.waveform)
    }

    func testCardLoadsWaveformOnceAndReflectsPlayback() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let waveform = DetailWaveform()
        let client = harness.makeService(playback: FacadePlayback(), permissions: GrantedPermissions(), waveform: waveform)
        _ = try await client.startRecording(source: .iphone)
        let saved = try await client.stopRecording()
        let id = try XCTUnwrap(saved).id
        let model = NoteDetailModel(client: client, noteID: id)
        await model.refresh()
        await model.loadWaveform()
        await model.loadWaveform()
        XCTAssertEqual(model.waveform, .samples([0.25, 0.75]))
        let loads = await waveform.loads
        XCTAssertEqual(loads, 1)
        await model.play()
        XCTAssertEqual(model.playback?.noteID, id.rawValue.uuidString.lowercased())
        XCTAssertEqual(model.playback?.durationSeconds, 2)
        await model.stopPlayback()
        XCTAssertNil(model.playback)
        try harness.files.delete(noteID: id)
        await model.refresh()
        XCTAssertNil(model.waveform)
        XCTAssertNil(model.playback)
    }

    func testDelayedWaveformCannotRestoreDeletedAudio() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let waveform = GatedWaveform()
        let client = harness.makeService(permissions: GrantedPermissions(), waveform: waveform)
        _ = try await client.startRecording(source: .iphone)
        let saved = try await client.stopRecording()
        let id = try XCTUnwrap(saved).id
        let model = NoteDetailModel(client: client, noteID: id)
        await model.refresh()
        let loading = Task { await model.loadWaveform() }
        await waveform.waitUntilStarted()
        try await client.delete(noteID: id)
        await model.refresh()
        await waveform.release()
        await loading.value
        XCTAssertNil(model.note)
        XCTAssertNil(model.waveform)
    }
}

private actor DetailWaveform: AudioWaveformAdapter {
    private(set) var loads = 0
    func waveform(at url: URL) -> [Float] { loads += 1; return [0.25, 0.75] }
}

import Observation
import XCTest
import WhimCore
@testable import WhimIPhone

@MainActor final class IPhoneModelIntegrationTests: XCTestCase {
    func testRecordAfterClosingHistoryDoesNotWaitForInlinePlay() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playStarted = expectation(description: "The inline Play command is pending")
        let playGate = AsyncStream<Void>.makeStream()
        let client = DeferredRecordingEventsClient(base: harness.makeService(permissions: GrantedPermissions()), beforePlayStarts: { _ in
            playStarted.fulfill()
            // Hold the boundary even when the caller cancels an already-running request.
            await Task.detached { for await _ in playGate.stream {} }.value
        })
        defer { playGate.continuation.finish(); client.cancel() }
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        await model.startRecording()
        await model.stopRecording()
        let id = try XCTUnwrap(model.notes.first?.id)
        model.openHistory()
        let playing = Task { await model.playInline(id) }
        await fulfillment(of: [playStarted], timeout: 1)
        // A foreground refresh can observe an idle player before the requested audio opens.
        await model.refreshInlinePlayback()
        let closing = Task { await model.closeHistory() }
        for _ in 0..<100 where model.isHistoryPresented { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(model.isHistoryPresented)

        let started = expectation(description: "Record is ready without waiting for inline Play")
        let capture = Task {
            await model.startRecording()
            XCTAssertNotNil(model.recording)
            started.fulfill()
        }
        await fulfillment(of: [started], timeout: 1)
        if model.recording != nil { await model.discardRecording() }
        playGate.continuation.finish()
        await playing.value
        await closing.value
        await capture.value
        XCTAssertNil(model.playback)
        let player = await client.playbackSnapshot()
        XCTAssertNil(player)
        if model.recording != nil { await model.discardRecording() }
    }

    func testSecondInlinePlayStartsWhileFirstNoteIsStillOpening() async throws {
        let harness = try WhimFacadeHarness(); defer { harness.remove() }
        let first = NoteID(), second = NoteID()
        for id in [first, second] {
            let url = harness.files.audioURL(for: id)
            try writeAudioFixture(to: url)
            _ = try await harness.store.saveFinalized(.init(id: id, recordingSessionID: .init(), title: "Note",
                titleSource: .timestamp, createdAt: Date(), duration: 2, source: .iphone,
                captureOutcome: .completed, requiresReview: false, audioURL: url))
        }
        let opening = expectation(description: "The first Note is still opening")
        let gate = AsyncStream<Void>.makeStream()
        let client = DeferredRecordingEventsClient(base: harness.makeService(playback: FacadePlayback(),
            permissions: GrantedPermissions()), beforePlayStarts: { id in
                guard id == first else { return }
                opening.fulfill()
                await Task.detached { for await _ in gate.stream {} }.value
            })
        defer { gate.continuation.finish(); client.cancel() }
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        model.openHistory()
        let slow = Task { await model.playInline(first) }
        await fulfillment(of: [opening], timeout: 1)

        let switched = expectation(description: "The second Note starts without waiting for the first")
        let fast = Task {
            await model.playInline(second)
            XCTAssertEqual(model.playback?.noteID, second.rawValue.uuidString.lowercased())
            switched.fulfill()
        }
        await fulfillment(of: [switched], timeout: 1)
        gate.continuation.finish()
        await slow.value
        await fast.value
        let playback = await client.playbackSnapshot()
        XCTAssertEqual(playback?.noteID, second.rawValue.uuidString.lowercased())
        await model.closeHistory()
    }

    func testSupersedingQueuedInlinePlayStillWaitsForPlayerCleanup() async throws {
        let harness = try WhimFacadeHarness(); defer { harness.remove() }
        let player = NavigationPlayback()
        let client = harness.makeService(playback: player, permissions: GrantedPermissions())
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        await model.startRecording(); await model.stopRecording()
        let first = try XCTUnwrap(model.notes.first?.id)
        await model.startRecording(); await model.stopRecording()
        let second = try XCTUnwrap(model.notes.first { $0.id != first }?.id)
        model.openHistory()
        await model.playInline(first)
        await player.arm()
        let stop = Task { await model.stopInlinePlayback() }
        await player.waitUntilHeld()

        let firstQueued = Task { await model.playInline(first) }
        await Task.yield()
        let earlyPlay = expectation(description: "Replacement must wait for the pending Stop")
        earlyPlay.isInverted = true
        let replacement = Task {
            await model.playInline(second)
            earlyPlay.fulfill()
        }
        await fulfillment(of: [earlyPlay], timeout: 0.2)
        await player.release()
        await stop.value
        await firstQueued.value
        await replacement.value
        XCTAssertEqual(model.playback?.noteID, second.rawValue.uuidString.lowercased())
        await model.closeHistory()
    }

    func testStartingFromIdleStopsPlayerOnlyAtTheCaptureBoundary() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = NavigationPlayback()
        let model = IPhoneModel(client: harness.makeService(playback: playback, permissions: GrantedPermissions()))
        await model.start()
        defer { model.stop() }

        await model.startRecording()
        let stops = await playback.stopCount
        XCTAssertNotNil(model.recording)
        XCTAssertEqual(stops, 1, "Only capture should stop the player when no inline playback is active")
        await model.discardRecording()
    }

    func testMatchingRecordingStartedEventAvoidsAnExtraActiveSessionRead() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let result = AsyncStream<Void>.makeStream()
        let started = expectation(description: "The service has started capture and published the Start event")
        let client = DeferredRecordingEventsClient(base: harness.makeService(permissions: GrantedPermissions()),
            beforeStartReturns: {
                started.fulfill()
                var values = result.stream.makeAsyncIterator()
                _ = await values.next()
            })
        defer { client.cancel(); result.continuation.finish() }
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }

        let reads = client.activeRecordingReadCount
        let starting = Task { await model.startRecording() }
        await fulfillment(of: [started], timeout: 10)
        for _ in 0..<200 where model.recording == nil { try await Task.sleep(for: .milliseconds(5)) }
        let eventRecording = model.recording
        XCTAssertNotNil(eventRecording, "The presentation must consume the Start event before the command returns")
        result.continuation.finish()
        await starting.value

        XCTAssertEqual(model.recording, eventRecording)
        XCTAssertEqual(client.activeRecordingReadCount, reads)
        await model.discardRecording()
    }

    func testExternalDiscardWinsOverDelayedStartResult() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let result = AsyncStream<Void>.makeStream()
        let started = expectation(description: "The service has started capture")
        let service = harness.makeService(permissions: GrantedPermissions())
        let client = DeferredRecordingEventsClient(base: service, beforeStartReturns: {
            started.fulfill()
            var values = result.stream.makeAsyncIterator()
            _ = await values.next()
        })
        defer { client.cancel(); result.continuation.finish() }
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }

        let starting = Task { await model.startRecording() }
        await fulfillment(of: [started], timeout: 10)
        try await service.discardRecording()
        for _ in 0..<200 where model.feedback != "Recording discarded" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.feedback, "Recording discarded")
        result.continuation.finish()
        await starting.value

        XCTAssertNil(model.recording)
        XCTAssertTrue(model.canBrowse)
    }

    func testDelayedStopEventPreservesCompletedSaveFeedback() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let stopped = expectation(description: "Real service Stop event held for late delivery")
        let client = DeferredRecordingEventsClient(base: harness.makeService(permissions: GrantedPermissions()), stopped: stopped)
        defer { client.cancel() }
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        await model.startRecording()
        client.holdEvents()
        await model.stopRecording()
        XCTAssertEqual(model.feedback, "Note saved")
        await fulfillment(of: [stopped], timeout: 1)
        let expectedRevision = model.revision + client.releaseEvents()
        for _ in 0..<200 where model.revision < expectedRevision {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertGreaterThanOrEqual(model.revision, expectedRevision, "Consume the held native events before checking feedback")
        XCTAssertEqual(model.feedback, "Note saved", "A late Stop event must preserve the command's confirmed save")
    }

    func testExternalStopUsesConfirmedNoteWithoutReadingItsDetail() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = DeferredRecordingEventsClient(base: harness.makeService(permissions: GrantedPermissions()))
        defer { client.cancel() }
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        await model.startRecording()
        XCTAssertNotNil(model.recording)

        let stopped = try await client.stopRecording()
        let saved = try XCTUnwrap(stopped)
        for _ in 0..<200 where model.feedback != "Note saved" || !model.notes.contains(where: { $0.id == saved.id }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.feedback, "Note saved")
        XCTAssertTrue(model.notes.contains(where: { $0.id == saved.id }))
        for _ in 0..<20 where client.noteDetailReadCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(client.noteDetailReadCount, 0, "The Stop event already confirms the durable Note")
    }

    func testRecordAndStopFinishBeforeInitialStartupProjection() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let onboarding = SuspendedPresentationOnboarding()
        let model = IPhoneModel(client: harness.makeService(permissions: GrantedPermissions(), onboarding: onboarding),
            onboardingCompletedHint: true)
        let starting = Task { await model.start() }
        await onboarding.waitUntilRead()
        XCTAssertTrue(model.captureReady, "Record is available before initial checks finish")
        let finished = expectation(description: "Record and Stop finish without joining startup")
        let capture = Task {
            await model.startRecording()
            XCTAssertNotNil(model.recording)
            XCTAssertFalse(model.isRecordingPending)
            await model.stopRecording()
            XCTAssertNil(model.recording)
            XCTAssertEqual(model.notes.count, 1)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 1)
        await onboarding.release()
        await capture.value
        await starting.value
        model.stop()
    }

    func testColdHistoryDefersFullSnapshotUntilOpened() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        var savedIDs: [NoteID] = []
        for offset in 0..<40 {
            let id = NoteID()
            let recording = FinalizedRecording(id: id, recordingSessionID: RecordingSessionID(),
                title: "Note \(offset)", titleSource: .timestamp, createdAt: Date(timeIntervalSince1970: Double(1_000 + offset)),
                duration: 1, source: .iphone, captureOutcome: .completed, requiresReview: false,
                audioURL: harness.files.audioURL(for: id))
            _ = try await harness.store.saveFinalized(recording)
            savedIDs.append(id)
        }
        let history = SuspendedHistorySnapshot()
        let onboarding = TestOnboarding()
        await onboarding.complete()
        let client = DeferredRecordingEventsClient(base: harness.makeService(permissions: GrantedPermissions(), onboarding: onboarding),
            beforeHistoryRead: { await history.wait() })
        defer { client.cancel() }
        let model = IPhoneModel(client: client, onboardingCompletedHint: true)
        defer { model.stop() }
        let started = expectation(description: "Startup finishes without reading the full library")
        let starting = Task { await model.start(); started.fulfill() }
        await fulfillment(of: [started], timeout: 1)
        for _ in 0..<200 where client.historyReadCount < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(model.isHistoryPresented)
        XCTAssertEqual(client.fullHistoryReadCount, 0, "Launch and recovery only need the newest Notes")

        model.openHistory()
        for _ in 0..<200 where client.fullHistoryReadCount == 0 { try await Task.sleep(for: .milliseconds(5)) }

        XCTAssertTrue(model.isHistoryPresented)
        XCTAssertEqual(model.notes.first?.id, savedIDs.last)
        XCTAssertLessThan(model.notes.count, savedIDs.count)
        XCTAssertEqual(client.fullHistoryReadCount, 1)
        await history.release()
        await starting.value
        for _ in 0..<200 where model.notes.count < savedIDs.count { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.notes.map(\.id), Array(savedIDs.reversed()))

        await model.closeHistory()
        await model.refresh()
        XCTAssertEqual(client.fullHistoryReadCount, 1, "A refresh with History closed only loads the newest Notes")
    }

    func testOpeningHistoryShowsSavedNotesBeforeInitialStartupProjection() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID()
        let url = harness.files.audioURL(for: id)
        try writeAudioFixture(to: url)
        _ = try await harness.store.saveFinalized(FinalizedRecording(id: id, recordingSessionID: RecordingSessionID(),
            title: "Saved Note", titleSource: .timestamp, createdAt: Date(), duration: 1, source: .iphone,
            captureOutcome: .completed, requiresReview: false, audioURL: url))
        let onboarding = SuspendedPresentationOnboarding()
        let model = IPhoneModel(client: harness.makeService(permissions: GrantedPermissions(), onboarding: onboarding),
            onboardingCompletedHint: true)
        defer { model.stop() }
        let starting = Task { await model.start() }
        await onboarding.waitUntilRead()

        model.openHistory()
        if model.notes.isEmpty {
            let loaded = expectation(description: "Saved Notes appear while startup status is pending")
            _ = withObservationTracking { model.notes } onChange: { loaded.fulfill() }
            await fulfillment(of: [loaded], timeout: 1)
        }
        XCTAssertTrue(model.isHistoryPresented)
        XCTAssertEqual(model.notes.map(\.id), [id])

        await onboarding.release()
        await starting.value
    }

    func testStorageFullDiscoveredAfterStartStopsAndPreservesRecording() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let old = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await harness.store.saveRecordingSession(old)
        try writeAudioFixture(to: harness.files.temporaryURL(for: old.id))
        let entered = expectation(description: "Deferred recovery entered")
        let gate = RecoveryClaimGate(entered: entered, cancelled: XCTestExpectation(description: "Unused cancellation"))
        let failure = OneStorageFailure()
        let client = harness.makeService(permissions: GrantedPermissions(),
            recoveryFiles: FailingRecoveryOwnership(base: harness.files, beforeClaim: {
                try gate.wait()
                try failure.check()
            }))
        let model = IPhoneModel(client: client)
        await model.start()
        await fulfillment(of: [entered], timeout: 1)
        await model.startRecording()
        let active = try XCTUnwrap(model.recording)
        gate.release()
        for _ in 0..<200 where model.maintenanceError == nil || model.recording != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(model.recording, "A blocking condition discovered later stops capture")
        let serviceRecording = try await client.activeRecording()
        XCTAssertNil(serviceRecording)
        let saved = try XCTUnwrap(model.notes.first { $0.id.rawValue.uuidString.lowercased() == active.noteID })
        XCTAssertTrue(saved.hasLocalAudio)
        XCTAssertEqual(model.visibleFailure?.action, .storageInstructions)
        XCTAssertTrue(model.feedback.contains("Recording stopped"))
        await model.retryVisibleFailure()
        XCTAssertNil(model.maintenanceError)
        _ = try await CaptureEntryService(client: client, source: .iphone).record()
        for _ in 0..<100 where model.recording == nil { try await Task.sleep(for: .milliseconds(5)) }
        _ = try await client.stopRecording()
        for _ in 0..<100 where model.recording != nil || model.feedback != "Note saved" {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.feedback, "Note saved", "A later Shortcut recording must not inherit the earlier stop reason")
        model.stop()
    }

    func testRepeatedSystemRecordKeepsElapsedTime() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService(permissions: GrantedPermissions())
        let model = IPhoneModel(client: client)
        await model.start()
        _ = try await client.startRecording(source: .iphone)
        await harness.recorder.emit(.elapsed(20))
        for _ in 0..<200 where model.elapsedSeconds != 20 { try await Task.sleep(for: .milliseconds(5)) }
        let events = client.events()
        _ = try await CaptureEntryService(client: client, source: .iphone).record()
        var iterator = events.makeAsyncIterator()
        _ = await iterator.next()
        // Let the independently subscribed presentation consume the same event.
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.elapsedSeconds, 20)
        try await client.discardRecording()
        model.stop()
    }

    func testCollapsedFailurePreservesRecoveryAndClearsWhenResolved() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let permissions = MutablePermissions()
        let model = IPhoneModel(client: harness.makeService(permissions: permissions))
        await model.start()
        defer { model.stop() }
        await model.startRecording()
        let failure = try XCTUnwrap(model.visibleFailure)
        XCTAssertEqual(model.failureCount, 1, "Permission denial is one issue, even after failed capture")
        model.collapseFailures()
        XCTAssertTrue(model.areFailuresCollapsed)
        XCTAssertEqual(model.visibleFailure, failure)
        await model.refresh()
        XCTAssertTrue(model.areFailuresCollapsed, "Refreshing the same issue must not reopen it")
        model.expandFailures()
        XCTAssertFalse(model.areFailuresCollapsed)
        XCTAssertEqual(model.visibleFailure?.action, .microphoneSettings)
        model.collapseFailures()
        await permissions.grant()
        await model.refresh()
        XCTAssertEqual(model.failureCount, 0)
        XCTAssertFalse(model.areFailuresCollapsed)
    }

    func testNewFailureExpandsCardAndCountsIndependentIssues() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(permissions: DeniedFacadePermissions()))
        await model.start()
        defer { model.stop() }
        model.collapseFailures()
        await model.perform { throw ConfigurationTestError.missingConfiguration }
        XCTAssertEqual(model.failureCount, 2)
        XCTAssertFalse(model.areFailuresCollapsed)
        XCTAssertEqual(model.visibleFailure?.action, .microphoneSettings)
        model.collapseFailures()
        XCTAssertTrue(model.areFailuresCollapsed)
        await model.perform {}
        XCTAssertEqual(model.failureCount, 1)
        XCTAssertTrue(model.areFailuresCollapsed, "Resolving one issue keeps the remaining notification collapsed")
    }

    func testMaintenanceFailureKeepsExistingAndNewNotesVisibleAndPlayable() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID()
        let url = harness.files.audioURL(for: id)
        try writeAudioFixture(to: url)
        _ = try await harness.store.saveFinalized(FinalizedRecording(id: id, recordingSessionID: RecordingSessionID(),
            title: "Saved Note", titleSource: .timestamp, createdAt: Date(), duration: 1, source: .iphone,
            captureOutcome: .completed, requiresReview: false, audioURL: url))
        let model = IPhoneModel(client: harness.makeService(playback: FacadePlayback(), permissions: GrantedPermissions(),
            recoveryFiles: FailingRecoveryOwnership(base: harness.files)))
        await model.start()
        for _ in 0..<100 where model.maintenanceError == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(model.maintenanceError)
        XCTAssertNil(model.historyError)
        XCTAssertTrue(model.notes.contains { $0.id == id })
        model.openHistory()
        await model.playInline(id)
        XCTAssertEqual(model.playback?.noteID, id.rawValue.uuidString.lowercased())
        await model.closeHistory()
        await model.startRecording()
        await model.stopRecording()
        let newest = try XCTUnwrap(model.notes.first { $0.id != id }).id
        model.openHistory()
        await model.playInline(newest)
        XCTAssertEqual(model.playback?.noteID, newest.rawValue.uuidString.lowercased())
        XCTAssertNil(model.error)
        XCTAssertEqual(model.notes.count, 2)
        model.stop()
    }

    func testDeletingDuringMaintenanceRestartsRemainingRecovery() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID()
        let url = harness.files.audioURL(for: id)
        try writeAudioFixture(to: url)
        _ = try await harness.store.saveFinalized(FinalizedRecording(id: id, recordingSessionID: RecordingSessionID(),
            title: "Delete me", titleSource: .timestamp, createdAt: Date(), duration: 1, source: .iphone,
            captureOutcome: .completed, requiresReview: false, audioURL: url))
        let orphan = RecordingSession(id: RecordingSessionID(), noteID: NoteID(), createdAt: Date(), source: .iphone)
        try await harness.store.saveRecordingSession(orphan)
        try writeAudioFixture(to: harness.files.temporaryURL(for: orphan.id))
        let entered = expectation(description: "Recovery entered")
        let cancelled = expectation(description: "Delete cancelled recovery")
        let gate = RecoveryClaimGate(entered: entered, cancelled: cancelled)
        let client = harness.makeService(permissions: GrantedPermissions(),
            recoveryFiles: FailingRecoveryOwnership(base: harness.files, beforeClaim: { try gate.wait() }))
        let model = IPhoneModel(client: client)
        await model.start()
        await fulfillment(of: [entered], timeout: 1)
        let deletion = Task { try await client.delete(noteID: id) }
        await fulfillment(of: [cancelled], timeout: 1)
        gate.release()
        try await deletion.value
        for _ in 0..<100 where !model.notes.contains(where: { $0.id == orphan.noteID }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(model.notes.contains { $0.id == orphan.noteID && $0.requiresReview })
        XCTAssertFalse(model.notes.contains { $0.id == id })
        model.stop()
    }

    func testClosingHistoryClearsItsPlaybackFailure() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(playback: FailsFirstPlayback(), permissions: GrantedPermissions()))
        await model.start()
        await model.startRecording(); await model.stopRecording()
        model.openHistory()
        await model.playInline(try XCTUnwrap(model.notes.first).id)
        XCTAssertEqual(model.error?.recovery.operation, .playback)
        await model.closeHistory()
        XCTAssertNil(model.error)
        model.stop()
    }

    func testPlaybackFailureRetriesTheSameNoteInsideHistory() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(playback: FailsFirstPlayback(), permissions: GrantedPermissions()))
        await model.start()
        await model.startRecording()
        await model.stopRecording()
        let id = try XCTUnwrap(model.notes.first).id
        model.openHistory()
        await model.playInline(id)
        XCTAssertEqual(model.visibleFailure?.operation, .playback)
        XCTAssertTrue(model.isHistoryPresented)
        await model.retryVisibleFailure()
        XCTAssertEqual(model.playback?.noteID, id.rawValue.uuidString.lowercased())
        XCTAssertNil(model.error)
        XCTAssertTrue(model.isHistoryPresented)
        model.stop()
    }

    func testPlaybackFailureBelongsToItsNoteUntilPlaybackSucceeds() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(playback: FailsFirstPlayback(), permissions: GrantedPermissions()))
        await model.start()
        await model.startRecording(); await model.stopRecording()
        await model.startRecording(); await model.stopRecording()
        let failed = try XCTUnwrap(model.notes.first).id
        let other = try XCTUnwrap(model.notes.last).id
        model.openHistory()
        await model.playInline(failed)
        XCTAssertNotNil(model.playbackFailure(for: failed))
        XCTAssertEqual(model.playbackFailure(for: failed), "The audio player could not open this Note. Try playback again.")
        XCTAssertNil(model.playbackFailure(for: other))
        await model.playInline(failed)
        XCTAssertNil(model.playbackFailure(for: failed))
        model.stop()
    }

    func testPlaybackFailureNotifiesRowsObservingTheirNote() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(playback: FailsFirstPlayback(), permissions: GrantedPermissions()))
        await model.start()
        await model.startRecording(); await model.stopRecording()
        let id = try XCTUnwrap(model.notes.first).id
        model.openHistory()
        let changed = expectation(description: "Row observing its playback failure re-renders")
        withObservationTracking { _ = model.playbackFailure(for: id) } onChange: { changed.fulfill() }
        await model.playInline(id)
        await fulfillment(of: [changed], timeout: 1)
        XCTAssertNotNil(model.playbackFailure(for: id))
        model.stop()
    }

    func testRecordingEventDuringStartupDoesNotWithholdCaptureReadiness() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let permissions = SlowPresentationPermissions(blockFirstMicrophone: true)
        let client = harness.makeService(permissions: permissions)
        let model = IPhoneModel(client: client)
        let starting = Task { await model.start() }
        await permissions.waitUntilMicrophoneBlocked()
        _ = try await client.startRecording(source: .iphone)
        for _ in 0..<100 where model.recording == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(model.recording)
        await permissions.releaseMicrophone()
        await permissions.waitUntilBlocked()
        XCTAssertTrue(model.captureReady, "A newer recording event must not discard readiness or permission")
        XCTAssertEqual(model.startupState?.microphone, .granted)
        await permissions.release()
        await starting.value
        await model.discardRecording()
        model.stop()
    }

    func testCompletingOnboardingDoesNotJoinSlowSettingsRefresh() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let permissions = SlowPresentationPermissions()
        let model = IPhoneModel(client: harness.makeService(permissions: permissions))
        let starting = Task { await model.start() }
        await permissions.waitUntilBlocked()
        let completed = expectation(description: "Onboarding routes before optional settings finish")
        let completion = Task { @MainActor in
            await model.perform { try await model.client.completeOnboarding() }
            XCTAssertTrue(model.onboardingCompleted)
            XCTAssertFalse(model.isPending)
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 1)
        await permissions.release()
        await completion.value; await starting.value
        model.stop()
    }

    func testRetryingUnrelatedFailureNeverStartsRecording() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(permissions: GrantedPermissions()))
        await model.start()
        await model.perform { throw WhimStoreError.missingNote }
        await model.retryVisibleFailure()
        XCTAssertNil(model.recording)
        let starts = await harness.recorder.startCount
        XCTAssertEqual(starts, 0)
        model.stop()
    }

    func testRetryingInlinePlaybackFailureNeverStartsRecording() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService(playback: FacadePlayback(), permissions: GrantedPermissions())
        _ = try await client.startRecording(source: .iphone)
        _ = try await client.stopRecording()
        let model = IPhoneModel(client: client)
        await model.start()
        let id = try XCTUnwrap(model.notes.first).id
        try harness.files.delete(noteID: id)
        model.openHistory()
        await model.playInline(id)
        XCTAssertNotNil(model.error)
        await model.retryVisibleFailure()
        XCTAssertNil(model.recording)
        let starts = await harness.recorder.startCount
        XCTAssertEqual(starts, 1)
        model.stop()
    }

    func testCapturePresentationDoesNotWaitForOptionalSettings() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let permissions = SlowPresentationPermissions()
        let model = IPhoneModel(client: harness.makeService(permissions: permissions))
        let starting = Task { await model.start() }
        await permissions.waitUntilBlocked()
        let captured = expectation(description: "Capture UI ready while optional settings are suspended")
        let capture = Task { @MainActor in
            await model.startRecording()
            XCTAssertNotNil(model.recording)
            XCTAssertFalse(model.isRecordingPending)
            await model.stopRecording()
            XCTAssertNil(model.recording)
            captured.fulfill()
        }
        await fulfillment(of: [captured], timeout: 1)
        await permissions.release()
        await starting.value
        await capture.value
        model.stop()
    }

    func testMeasuredToneReachesRecordingPresentationAndResetsForNextSession() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(permissions: GrantedPermissions()))
        await model.start()
        defer { model.stop() }
        await model.startRecording()
        let samples = (0..<1600).map { Float(0.5 * sin(2 * .pi * 800 * Double($0) / 16000)) }
        let signal = RecordingSignal.measure(samples, sampleRate: 16000)
        await harness.recorder.emit(.signal(signal))
        await harness.recorder.emit(.elapsed(1))
        for _ in 0..<200 where model.elapsedSeconds != 1 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.peakPowerDBFS, Double(signal.peakPowerDBFS), accuracy: 0.01)
        XCTAssertEqual(model.recordingTone, Double(signal.tone), accuracy: 0.015)
        let heldTone = model.recordingTone
        let heldPower = model.peakPowerDBFS
        await harness.recorder.emit(.elapsed(20))
        for _ in 0..<200 where model.elapsedSeconds != 20 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.recordingTone, heldTone, "Elapsed time must not drive tone")
        XCTAssertEqual(model.peakPowerDBFS, heldPower, "Elapsed time must not drive volume")
        await model.discardRecording()
        await model.startRecording()
        XCTAssertEqual(model.recordingTone, 0)
        XCTAssertEqual(model.peakPowerDBFS, -160)
        await model.discardRecording()
    }

    func testRecordingClosesHistoryAndStopStaysIdle() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(permissions: GrantedPermissions()))
        await model.start()
        defer { model.stop() }
        model.openHistory()
        XCTAssertTrue(model.isHistoryPresented)
        await model.startRecording()
        XCTAssertFalse(model.isHistoryPresented)
        XCTAssertFalse(model.canBrowse)
        model.openHistory()
        XCTAssertFalse(model.isHistoryPresented)
        await model.stopRecording()
        XCTAssertTrue(model.canBrowse)
        XCTAssertFalse(model.isHistoryPresented)
    }

    func testWaveformDoesNotSurviveAudioRemoval() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService(permissions: GrantedPermissions())
        _ = try await client.startRecording(source: .iphone)
        let saved = try await client.stopRecording()
        let id = try XCTUnwrap(saved).id
        let first = try await client.waveform(noteID: id)
        guard case .samples(let samples) = first else { return XCTFail("Expected audio samples") }
        XCTAssertEqual(samples.count, 64)
        XCTAssertTrue(samples.allSatisfy { $0.isFinite && (0...1).contains($0) })
        try harness.files.delete(noteID: id)
        let removed = try await client.waveform(noteID: id)
        XCTAssertEqual(removed, .unavailable)
    }

    func testSettingsEventKeepsHistorySnapshotUnlessAnEventWasMissed() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = DeferredRecordingEventsClient(base: harness.makeService(permissions: GrantedPermissions()))
        client.holdEvents()
        defer { client.cancel() }
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        for _ in 0..<200 where client.historyReadCount < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(client.historyReadCount, 2, "Initial load and recovery refresh must have issued their reads")
        XCTAssertNotEqual(model.settings?.preferences.retentionPolicy, .never)

        await harness.preferences.save(.init(retentionPolicy: .never, transcriptionEnabled: true, transcriptionLocaleIdentifier: nil))
        client.emit(.init(sequence: 1, type: .settingsChanged))
        for _ in 0..<200 where model.settings?.preferences.retentionPolicy != .never || model.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.settings?.preferences.retentionPolicy, .never)
        XCTAssertEqual(client.historyReadCount, 2, "A settings-only event must leave History alone")

        let id = NoteID()
        _ = try await harness.store.saveFinalized(FinalizedRecording(id: id, recordingSessionID: RecordingSessionID(),
            title: "Note from the missing event", titleSource: .timestamp, createdAt: Date(), duration: 1, source: .iphone,
            captureOutcome: .completed, requiresReview: false, audioURL: harness.files.audioURL(for: id)))
        client.emit(.init(sequence: 3, type: .settingsChanged))
        for _ in 0..<200 where model.notes.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.notes.map(\.id), [id], "A missed event still triggers a full snapshot")
    }

    func testHistoryIgnoresDuplicateNoteUpdatesAndKeepsLocalWaveformUntilExpiry() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let id = NoteID()
        let url = harness.files.audioURL(for: id)
        try writeAudioFixture(to: url)
        _ = try await harness.store.saveFinalized(FinalizedRecording(id: id, recordingSessionID: RecordingSessionID(),
            title: "Saved Note", titleSource: .timestamp, createdAt: Date(), duration: 1, source: .iphone,
            captureOutcome: .completed, requiresReview: false, audioURL: url))
        let client = DeferredRecordingEventsClient(base: harness.makeService(permissions: GrantedPermissions()),
            stopped: XCTestExpectation(description: "No Stop commands in this fixture"))
        client.holdEvents()
        defer { client.cancel() }
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        let original = try XCTUnwrap(model.notes.first)
        await model.loadWaveform(id)
        let waveform = try XCTUnwrap(model.waveforms[id])
        guard case .samples = waveform else { return XCTFail("Expected a cached waveform") }

        let invalidated = expectation(description: "A duplicate event leaves the observed History unchanged")
        invalidated.isInverted = true
        withObservationTracking { _ = model.notes } onChange: { invalidated.fulfill() }
        let revision = model.revision
        client.emit(.init(sequence: 1, type: .noteChanged, note: original))
        await fulfillment(of: [invalidated], timeout: 0.1)
        XCTAssertGreaterThan(model.revision, revision, "Consume the duplicate before checking for invalidation")

        try await harness.store.updateTitle(noteID: id, title: "Updated Note", source: .timestamp)
        let updated = try await harness.store.note(id: id)
        client.emit(.init(sequence: 2, type: .noteChanged, note: NoteProjection(note: try XCTUnwrap(updated))))
        for _ in 0..<100 where model.notes.first?.title != "Updated Note" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.notes.first?.title, "Updated Note")
        XCTAssertEqual(model.waveforms[id], waveform)

        _ = try await harness.store.apply(.receipt(.init(attemptID: AttemptID(), noteID: id,
            receivedAt: Date(), statusCode: 204)), to: id)
        let marked = try await harness.store.markAudioExpired(noteID: id, at: Date())
        XCTAssertTrue(marked)
        let expired = try await harness.store.note(id: id)
        client.emit(.init(sequence: 3, type: .noteChanged, note: NoteProjection(note: try XCTUnwrap(expired))))
        for _ in 0..<100 where model.notes.first?.hasLocalAudio == true { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.notes.first?.hasLocalAudio, false)
        XCTAssertNil(model.waveforms[id])
    }

    func testHistoryInsertsIncomingNotesInTimelineOrder() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = DeferredRecordingEventsClient(base: harness.makeService(permissions: GrantedPermissions()),
            stopped: XCTestExpectation(description: "No Stop commands in this fixture"))
        client.holdEvents()
        defer { client.cancel() }
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }

        let earlierID = NoteID(rawValue: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001")))
        let laterID = NoteID(rawValue: try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002")))
        let newestID = NoteID()
        let date = Date()
        for (index, fixture) in [(laterID, date), (earlierID, date), (newestID, date.addingTimeInterval(1))].enumerated() {
            let (id, createdAt) = fixture
            let note = try await harness.store.saveFinalized(FinalizedRecording(id: id, recordingSessionID: RecordingSessionID(),
                title: "Saved Note", titleSource: .timestamp, createdAt: createdAt, duration: 1, source: .iphone,
                captureOutcome: .completed, requiresReview: false, audioURL: harness.files.audioURL(for: id)))
            client.emit(.init(sequence: UInt64(index + 1), type: .noteChanged, note: NoteProjection(note: note)))
        }
        let expected = [newestID, earlierID, laterID]
        for _ in 0..<100 where model.notes.map(\.id) != expected { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.notes.map(\.id), expected)
    }

    func testClosingHistoryStopsInlinePlayback() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService(playback: FacadePlayback(), permissions: GrantedPermissions())
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        await model.startRecording()
        await model.stopRecording()
        let id = try XCTUnwrap(model.notes.first).id
        model.openHistory()
        await model.playInline(id)
        XCTAssertEqual(model.playback?.noteID, id.rawValue.uuidString.lowercased())
        await model.closeHistory()
        XCTAssertNil(model.playback)
        let hardwareState = await client.playbackSnapshot()
        XCTAssertNil(hardwareState)
    }

    func testExternalRecordingClosesHistory() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService(permissions: GrantedPermissions())
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        model.openHistory()
        _ = try await client.startRecording(source: .iphone)
        for _ in 0..<100 where model.recording == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(model.recording)
        XCTAssertFalse(model.isHistoryPresented)
        XCTAssertFalse(model.canBrowse)
        await model.discardRecording()
    }

    func testDeletingNoteDuringDecodeCannotRestoreWaveformAndDoesNotBlockCapture() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let decoder = GatedWaveform()
        let client = harness.makeService(permissions: GrantedPermissions(), waveform: decoder)
        _ = try await client.startRecording(source: .iphone)
        let saved = try await client.stopRecording()
        let id = try XCTUnwrap(saved).id
        let query = Task { try await client.waveform(noteID: id) }
        await decoder.waitUntilStarted()
        _ = try await client.startRecording(source: .iphone)
        try await client.delete(noteID: id)
        await decoder.release()
        let result = try await query.value
        XCTAssertEqual(result, .unavailable)
        let active = try await client.activeRecording()
        XCTAssertNotNil(active)
        try await client.discardRecording()
    }

    func testStaleInlineSnapshotCannotReplaceNewPlayerOrReopenDismissedHistory() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let hardware = InlinePlaybackHardware()
        let model = IPhoneModel(client: harness.makeService(playback: hardware, permissions: GrantedPermissions()))
        await model.start()
        defer { model.stop() }
        await model.startRecording(); await model.stopRecording()
        let first = try XCTUnwrap(model.notes.first).id
        await model.startRecording(); await model.stopRecording()
        let second = try XCTUnwrap(model.notes.first(where: { $0.id != first })).id
        model.openHistory()
        await model.playInline(first)
        await hardware.arm()
        let old = Task { await model.refreshInlinePlayback() }
        await hardware.waitUntilHeld()
        await model.playInline(second)
        await hardware.release()
        await old.value
        XCTAssertEqual(model.playback?.noteID, second.rawValue.uuidString.lowercased())
        await hardware.arm()
        let dismissed = Task { await model.refreshInlinePlayback() }
        await hardware.waitUntilHeld()
        await model.closeHistory()
        await hardware.release()
        await dismissed.value
        XCTAssertNil(model.playback)
        XCTAssertFalse(model.isHistoryPresented)
    }

    func testOpeningNoteDoesNotWaitForOptionalSettings() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let permissions = SlowPresentationPermissions()
        let client = harness.makeService(permissions: permissions)
        _ = try await client.startRecording(source: .iphone)
        let saved = try await client.stopRecording()
        let note = try XCTUnwrap(saved)
        let model = IPhoneModel(client: client)
        let starting = Task { await model.start() }
        await permissions.waitUntilBlocked()
        model.openHistory()
        let opened = expectation(description: "Note detail is available while optional settings are suspended")
        let navigation = Task {
            let mayNavigate = await model.prepareForNavigation()
            XCTAssertTrue(mayNavigate)
            let detail = NoteDetailModel(client: client, noteID: note.id)
            await detail.refresh()
            XCTAssertEqual(detail.note?.id, note.id.rawValue.uuidString.lowercased())
            opened.fulfill()
        }
        await fulfillment(of: [opened], timeout: 2)
        await permissions.release()
        await navigation.value
        await starting.value
        model.stop()
    }

    func testOpeningSettingsDoesNotWaitForAnExistingFullRefresh() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = GatedPlayback()
        let model = IPhoneModel(client: harness.makeService(playback: playback, permissions: GrantedPermissions()))
        await model.start()
        defer { model.stop() }
        await playback.arm()
        let refreshing = Task { await model.refresh() }
        await playback.waitForSnapshot(1)

        let opened = expectation(description: "Settings opens while the full refresh is suspended")
        let navigation = Task {
            let mayNavigate = await model.prepareForNavigation(requiresSettings: true)
            XCTAssertTrue(mayNavigate)
            XCTAssertNotNil(model.settings)
            opened.fulfill()
        }
        await fulfillment(of: [opened], timeout: 2)
        await playback.release(1)
        await navigation.value
        await refreshing.value
    }

    func testFirstSettingsOpeningLoadsItsProjectionWithoutWaitingForPlaybackSnapshot() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = GatedPlayback()
        let model = IPhoneModel(client: harness.makeService(playback: playback, permissions: GrantedPermissions()))
        defer { model.stop() }
        await playback.arm()

        let opened = expectation(description: "Settings loads independently of the playback snapshot")
        let navigation = Task {
            let mayNavigate = await model.prepareForNavigation(requiresSettings: true)
            XCTAssertTrue(mayNavigate)
            XCTAssertEqual(model.settings?.preferences, .default)
            opened.fulfill()
        }
        await fulfillment(of: [opened], timeout: 2)
        await playback.release(1)
        await navigation.value
    }

    func testWarmSettingsOpensWhileSystemStatusRefreshIsSuspended() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let permissions = SlowPresentationPermissions()
        await permissions.release()
        let model = IPhoneModel(client: harness.makeService(permissions: permissions))
        await model.start()
        defer { model.stop() }
        XCTAssertNotNil(model.settings)
        await permissions.holdNotifications()

        let opened = expectation(description: "Settings opens with its last projection")
        let navigation = Task {
            let mayNavigate = await model.prepareForNavigation(requiresSettings: true)
            XCTAssertTrue(mayNavigate)
            opened.fulfill()
        }
        await permissions.waitUntilBlocked()
        await fulfillment(of: [opened], timeout: 1)
        XCTAssertEqual(model.settings?.permissions.notifications, .granted)
        XCTAssertNil(model.settingsForEditing)
        await permissions.release(.denied)
        await navigation.value
        for _ in 0..<100 where model.settingsForEditing == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.settings?.permissions.notifications, .denied)
        XCTAssertEqual(model.settingsForEditing?.permissions.notifications, .denied)
    }

    func testWebhookTestFailureUpdatesTheErrorLogWithoutReloadingHistory() async throws {
        let harness = try WhimFacadeHarness(responses: [HTTPResponse(statusCode: 422)])
        defer { harness.remove() }
        try writeAudioFixture(to: harness.root.appendingPathComponent("test.m4a"))
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let client = DeferredRecordingEventsClient(base: harness.makeService(permissions: GrantedPermissions()))
        defer { client.cancel() }
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        for _ in 0..<100 where client.historyReadCount < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let historyReads = client.historyReadCount
        let changed = expectation(description: "The error log can refresh after the failed test")
        withObservationTracking { _ = model.revision } onChange: { changed.fulfill() }

        let editor = WebhookEditor(client: client)
        await editor.test()
        XCTAssertTrue(editor.message?.contains("HTTP 422") == true)
        await fulfillment(of: [changed], timeout: 1)

        let log = WebhookErrorLog(client: client.base)
        await log.refresh()
        XCTAssertEqual(log.entries.map(\.status), ["HTTP 422"])
        XCTAssertEqual(client.historyReadCount, historyReads)
    }

    func testOnboardingWebhookSaveRefreshesSettingsWithoutReloadingHistory() async throws {
        let harness = try WhimFacadeHarness(); defer { harness.remove() }
        let client = DeferredRecordingEventsClient(base: harness.makeService(permissions: GrantedPermissions()))
        defer { client.cancel() }
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        XCTAssertNotNil(model.settings)
        XCTAssertNil(model.settings?.webhook)
        // Wait for the startup maintenance pass to request its History snapshot.
        for _ in 0..<100 where client.historyReadCount < 2 { try await Task.sleep(for: .milliseconds(5)) }
        let historyReads = client.historyReadCount
        let refreshed = expectation(description: "Saving the webhook refreshes Settings")
        withObservationTracking { _ = model.settings } onChange: { refreshed.fulfill() }

        let editor = WebhookEditor(client: client)
        editor.endpoint = "https://example.com/onboarding"
        await editor.saveIfNeeded()

        XCTAssertNil(editor.error)
        await fulfillment(of: [refreshed], timeout: 1)
        XCTAssertEqual(model.settings?.webhook?.destination.path, "/onboarding")
        XCTAssertEqual(client.historyReadCount, historyReads)
    }

    func testRepeatedHistoryDismissalDoesNotCancelPendingSettingsNavigation() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let permissions = SlowPresentationPermissions()
        let model = IPhoneModel(client: harness.makeService(permissions: permissions))
        await model.refreshCapture()
        model.openHistory()
        await model.closeHistory()

        let navigation = Task { await model.prepareForNavigation(requiresSettings: true) }
        await permissions.waitUntilBlocked()
        await model.closeHistory()
        await permissions.release()

        let mayNavigate = await navigation.value
        XCTAssertTrue(mayNavigate)
        XCTAssertNotNil(model.settings)
        XCTAssertFalse(model.isHistoryPresented)
    }

    func testIdleNavigationAndHistoryDismissalDoNotStopThePlayer() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = NavigationPlayback()
        let model = IPhoneModel(client: harness.makeService(playback: playback, permissions: GrantedPermissions()))
        await model.start()
        defer { model.stop() }

        let settingsOpened = await model.prepareForNavigation(requiresSettings: true)
        model.openHistory()
        let detailOpened = await model.prepareForNavigation()
        await model.closeHistory()

        XCTAssertTrue(settingsOpened)
        XCTAssertTrue(detailOpened)
        let stops = await playback.stopCount
        XCTAssertEqual(stops, 0, "Idle navigation has no player cleanup to wait for")
    }

    func testNavigationCannotReappearAfterRecordingStartsDuringPlayerCleanup() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = NavigationPlayback()
        let client = harness.makeService(playback: playback, permissions: GrantedPermissions())
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        await model.startRecording(); await model.stopRecording()
        let note = try XCTUnwrap(model.notes.first)
        model.openHistory()
        await model.playInline(note.id)
        await playback.arm()
        let navigation = Task { await model.prepareForNavigation() }
        await playback.waitUntilHeld()
        _ = try await client.startRecording(source: .iphone)
        await playback.release()
        let mayNavigate = await navigation.value
        XCTAssertFalse(mayNavigate)
        XCTAssertNotNil(model.recording)
        await model.discardRecording()
    }

    func testFinishedExternalRecordingStillCancelsPendingNavigation() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = NavigationPlayback()
        let client = harness.makeService(playback: playback, permissions: GrantedPermissions())
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        await model.startRecording(); await model.stopRecording()
        let note = try XCTUnwrap(model.notes.first)
        model.openHistory()
        await model.playInline(note.id)
        await playback.arm()
        let navigation = Task { await model.prepareForNavigation() }
        await playback.waitUntilHeld()
        _ = try await client.startRecording(source: .iphone)
        try await client.discardRecording()
        await model.refresh()
        await playback.release()
        let mayNavigate = await navigation.value
        XCTAssertFalse(mayNavigate, "Finishing capture must not revive navigation canceled at its start")
    }

    func testInactiveInlinePlayerDefersSnapshotsUntilForeground() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let hardware = InlinePlaybackHardware()
        let model = IPhoneModel(client: harness.makeService(playback: hardware, permissions: GrantedPermissions()))
        await model.start()
        defer { model.stop() }
        await model.startRecording(); await model.stopRecording()
        let id = try XCTUnwrap(model.notes.first).id
        model.openHistory()
        await model.playInline(id)
        await model.setSceneActive(false)
        await hardware.stop()
        await model.refreshInlinePlayback()
        XCTAssertTrue(model.playback?.isPlaying == true, "An inactive presentation does not poll hardware")
        await model.setSceneActive(true)
        XCTAssertNil(model.playback, "Foreground reconciles playback completion")
        await model.closeHistory()
    }

    func testLaunchCaptureAndDiscardReflectCanonicalState() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(permissions: GrantedPermissions()))
        await model.start()
        defer { model.stop() }
        XCTAssertNotNil(model.settings)
        await model.startRecording()
        XCTAssertNotNil(model.recording)
        await model.startRecording()
        let count = await harness.recorder.startCount
        XCTAssertEqual(count, 1)
        await model.discardRecording()
        XCTAssertNil(model.recording)
        XCTAssertTrue(model.notes.isEmpty)
    }
    func testStopCreatesNoteAndResetClearsAllPresentationState() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(permissions: GrantedPermissions()))
        await model.start()
        defer { model.stop() }
        await model.startRecording()
        await model.stopRecording()
        XCTAssertEqual(model.notes.count, 1)
        XCTAssertNil(model.recording)
        await model.perform { try await model.client.completeOnboarding() }
        XCTAssertEqual(model.settings?.onboardingCompleted, true)
        await model.perform { try await model.client.reset() }
        XCTAssertTrue(model.notes.isEmpty)
        XCTAssertEqual(model.settings?.onboardingCompleted, false)
    }
    func testSlowRetryDoesNotPreventStartingAndStoppingAnotherRecording() async throws {
        let harness = try WhimFacadeHarness(responses: [.init(statusCode: 400), .init(statusCode: 204)])
        defer { harness.remove() }
        _ = try await harness.configuration.save(.init(endpoint: "https://example.com/whim"))
        let model = IPhoneModel(client: harness.makeService(permissions: GrantedPermissions()))
        await model.start()
        defer { model.stop() }
        await model.startRecording()
        await model.stopRecording()
        for _ in 0..<100 where model.notes.first?.status != .failed { try await Task.sleep(for: .milliseconds(5)) }
        let id = try XCTUnwrap(model.notes.first).id
        await harness.transport.suspendResponses()
        let retry = Task { await model.perform { try await model.client.retry(noteID: id) } }
        await harness.transport.waitForRequestCount(2)
        await model.startRecording()
        XCTAssertNotNil(model.recording, "A network request must not block capture")
        await model.stopRecording()
        XCTAssertNil(model.recording)
        await harness.transport.resumeResponses()
        await retry.value
        XCTAssertEqual(model.notes.count, 2)
    }
    func testForegroundRefreshClearsResolvedPermissionError() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let permissions = MutablePermissions()
        let model = IPhoneModel(client: harness.makeService(permissions: permissions))
        await model.start()
        defer { model.stop() }
        await model.startRecording()
        XCTAssertNotNil(model.error)
        await permissions.grant()
        await model.refresh()
        XCTAssertEqual(model.settings?.permissions.microphone, .granted)
        XCTAssertNil(model.error)
    }
    func testPermissionReviewIsOfferedOnlyUntilThePermissionsPageHasBeenVisited() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let suite = "permission-review-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = harness.makeService(permissions: MutablePermissions())
        let model = IPhoneModel(client: client, permissionReviewDefaults: defaults)
        await model.start()
        defer { model.stop() }
        XCTAssertTrue(model.offersPermissionReview, "Missing permissions should offer a single review entry point")
        model.markPermissionsReviewed()
        XCTAssertFalse(model.offersPermissionReview, "Visiting the page is enough; granting permission is optional")
        let relaunched = IPhoneModel(client: client, permissionReviewDefaults: defaults)
        await relaunched.start()
        defer { relaunched.stop() }
        XCTAssertFalse(relaunched.offersPermissionReview, "The visit must survive app relaunch")
        try await client.reset()
        for _ in 0..<100 where !model.offersPermissionReview { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(model.offersPermissionReview, "Reset restores permission-review guidance")
    }
    func testPermissionReviewIsHiddenWhenAllPermissionsAreGranted() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let suite = "permission-review-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let permissions = MutablePermissions()
        let model = IPhoneModel(client: harness.makeService(permissions: permissions), permissionReviewDefaults: defaults)
        await model.start()
        defer { model.stop() }
        XCTAssertTrue(model.offersPermissionReview)
        await permissions.grant()
        await model.refresh()
        XCTAssertFalse(model.offersPermissionReview)
    }
    func testDeniedPermissionShowsSanitizedError() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(permissions: DeniedFacadePermissions()))
        await model.start()
        defer { model.stop() }
        await model.startRecording()
        XCTAssertNil(model.recording)
        XCTAssertEqual(model.error?.message, "Microphone access is required. Open Settings to allow access.")
    }
    func testExternalCaptureUpdatesObserverAndRestartsWithoutLosingState() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let client = harness.makeService(permissions: GrantedPermissions())
        let model = IPhoneModel(client: client)
        await model.start()
        await model.start()
        _ = try await client.startRecording(source: .iphone)
        for _ in 0..<100 where model.recording == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(model.recording)
        model.stop()
        _ = try await client.stopRecording()
        await model.start()
        defer { model.stop() }
        XCTAssertNil(model.recording)
        XCTAssertEqual(model.notes.count, 1)
        let note = try XCTUnwrap(model.notes.first)
        try await client.delete(noteID: note.id)
        for _ in 0..<100 where !model.notes.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(model.notes.isEmpty)
    }
    func testResetEventsCannotBeUndoneByAnOlderSuspendedSnapshot() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = GatedPlayback()
        let client = harness.makeService(playback: playback, permissions: GrantedPermissions())
        let model = IPhoneModel(client: client)
        await model.start()
        defer { model.stop() }
        await model.startRecording(); await model.stopRecording()
        await playback.arm(2)
        let loading = Task { await model.refresh() }
        await playback.waitForSnapshot(1)
        try await client.reset()
        for _ in 0..<100 where !model.notes.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(model.notes.isEmpty)
        await playback.release(1)
        await playback.waitForSnapshot(2)
        XCTAssertTrue(model.notes.isEmpty, "An older snapshot must not resurrect the deleted Note even temporarily")
        await playback.release(2)
        await loading.value
        XCTAssertEqual(model.settings?.onboardingCompleted, false)
    }
    func testStoppedObserversCannotOverwriteRestartedPresentation() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let playback = GatedPlayback()
        let client = harness.makeService(playback: playback, permissions: GrantedPermissions())
        let model = IPhoneModel(client: client)
        await model.start()
        await playback.arm()
        let old = Task { await model.refresh() }
        await playback.waitForSnapshot(1)
        model.stop()
        _ = try await client.startRecording(source: .iphone)
        await model.start()
        defer { model.stop() }
        XCTAssertNotNil(model.recording)
        await playback.release(1)
        await old.value
        XCTAssertNotNil(model.recording)
        try await client.discardRecording()
    }
    func testConcurrentRefreshesRetainFinalResetState() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let model = IPhoneModel(client: harness.makeService(permissions: GrantedPermissions()))
        await model.start()
        defer { model.stop() }
        await model.startRecording()
        await model.stopRecording()
        let first = Task { await model.refresh() }
        let second = Task { await model.refresh() }
        await model.perform { try await model.client.reset() }
        await first.value; await second.value
        XCTAssertTrue(model.notes.isEmpty)
        XCTAssertNil(model.recording)
        XCTAssertFalse(model.isRefreshing)
        XCTAssertEqual(model.settings?.onboardingCompleted, false)
    }
    func testNewPresentationInstanceReadsExistingNotesPreferencesAndAudio() async throws {
        let harness = try WhimFacadeHarness()
        defer { harness.remove() }
        let original = harness.makeService(playback: FacadePlayback(), permissions: GrantedPermissions())
        _ = try await original.startRecording(source: .iphone)
        let saved = try await original.stopRecording()
        let id = try XCTUnwrap(saved).id
        try await original.updatePreferences(.init(retentionPolicy: .never, transcriptionEnabled: false, transcriptionLocaleIdentifier: "es-ES"))
        let replacement = IPhoneModel(client: harness.makeService(playback: FacadePlayback(), permissions: GrantedPermissions()))
        await replacement.start()
        defer { replacement.stop() }
        XCTAssertEqual(replacement.notes.map(\.id), [id])
        XCTAssertEqual(replacement.settings?.preferences.retentionPolicy, .never)
        XCTAssertEqual(replacement.settings?.preferences.transcriptionLocaleIdentifier, "es-ES")
        let playback = try await replacement.client.playNote(id)
        XCTAssertTrue(playback.isPlaying)
    }

}

actor GrantedPermissions: PermissionAdapter {
    func status(_ kind: PermissionKind) -> PermissionStatus { .granted }
    func request(_ kind: PermissionKind) -> PermissionStatus { .granted }
    func openSettings() {}
}

@MainActor final class LegacyUpgradeIntegrationTests: XCTestCase {
    func testPreMigrationStoreAndPreferencesOpenInSwiftUIPresentation() async throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "legacy-v1", withExtension: nil, subdirectory: "Fixtures"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: fixture, to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        // Relocation is fixture setup only: the app retains its existing paths unchanged.
        try relocateLegacyAudio(root: root)
        let suite = "whim.upgrade." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let domain = try PropertyListSerialization.propertyList(from: Data(contentsOf: root.appendingPathComponent("preferences.plist")), format: nil)
        defaults.setPersistentDomain(try XCTUnwrap(domain as? [String: Any]), forName: suite)
        let harness = try WhimFacadeHarness(root: root)
        let credentials = try JSONDecoder().decode(StoredWebhookCredentials.self, from: Data(contentsOf: root.appendingPathComponent("credentials.json")))
        let revision = try JSONDecoder().decode(ConfigurationRevisionID.self, from: Data(contentsOf: root.appendingPathComponent("revision.json")))
        await harness.credentials.save(credentials, for: revision)
        let preferences = try UserDefaultsPreferenceStore(suiteName: suite)
        let model = IPhoneModel(client: harness.makeService(isConnected: { false }, playback: FacadePlayback(), permissions: GrantedPermissions(), preferences: preferences, onboarding: UserDefaultsOnboardingStore(suiteName: suite)))
        await model.start()
        defer { model.stop() }
        XCTAssertEqual(model.notes.count, 2)
        XCTAssertEqual(model.notes.filter { $0.status == .sent }.count, 1)
        XCTAssertEqual(model.notes.filter { $0.status == .queued }.count, 1)
        XCTAssertEqual(model.settings?.onboardingCompleted, true)
        XCTAssertEqual(model.settings?.preferences.retentionPolicy, .never)
        XCTAssertEqual(model.settings?.preferences.transcriptionEnabled, false)
        XCTAssertEqual(model.settings?.preferences.transcriptionLocaleIdentifier, "es-ES")
        XCTAssertEqual(model.settings?.webhook?.hasBearerToken, true)
        XCTAssertEqual(model.settings?.webhook?.hasHMACSecret, true)
        for note in model.notes {
            let detail = try await model.client.note(id: note.id)
            XCTAssertEqual(detail?.hasLocalAudio, true)
            let playback = try await model.client.playNote(note.id)
            XCTAssertTrue(playback.isPlaying)
            await model.client.stopPlayback()
        }
    }
}

private actor SuspendedHistorySnapshot {
    private var released = false
    private var reads: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { reads.append($0) }
    }
    func release() {
        released = true
        reads.forEach { $0.resume() }
        reads = []
    }
}

private actor SuspendedPresentationOnboarding: OnboardingStoring {
    private var released = false
    private var reads: [CheckedContinuation<Void, Never>] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func isComplete() async -> Bool {
        if !released {
            await withCheckedContinuation { reads.append($0); waiters.forEach { $0.resume() }; waiters = [] }
        }
        return true
    }
    func waitUntilRead() async {
        if !reads.isEmpty { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() { released = true; reads.forEach { $0.resume() }; reads = [] }
    func complete() {}
    func reset() {}
}

private final class OneStorageFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = true
    func check() throws {
        let fails = lock.withLock { let result = pending; pending = false; return result }
        if fails { throw POSIXError(.ENOSPC) }
    }
}

private actor SlowPresentationPermissions: PermissionAdapter {
    private var notificationStatus: PermissionStatus = .granted
    private let blockFirstMicrophone: Bool
    private var microphoneReads = 0
    private var microphoneContinuation: CheckedContinuation<Void, Never>?
    private var microphoneWaiters: [CheckedContinuation<Void, Never>] = []
    init(blockFirstMicrophone: Bool = false) { self.blockFirstMicrophone = blockFirstMicrophone }
    func waitUntilMicrophoneBlocked() async {
        if microphoneContinuation != nil { return }
        await withCheckedContinuation { microphoneWaiters.append($0) }
    }
    func releaseMicrophone() { microphoneContinuation?.resume(); microphoneContinuation = nil }
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    func status(_ kind: PermissionKind) async -> PermissionStatus {
        if kind == .microphone {
            microphoneReads += 1
            if blockFirstMicrophone, microphoneReads == 1 {
                await withCheckedContinuation {
                    microphoneContinuation = $0
                    microphoneWaiters.forEach { $0.resume() }; microphoneWaiters = []
                }
            }
        }
        if kind == .notifications, !released {
            await withCheckedContinuation { continuation = $0; waiters.forEach { $0.resume() }; waiters = [] }
        }
        return kind == .notifications ? notificationStatus : .granted
    }
    func waitUntilBlocked() async {
        if continuation != nil { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release(_ status: PermissionStatus = .granted) {
        notificationStatus = status
        released = true
        continuation?.resume()
        continuation = nil
    }
    func holdNotifications() { released = false }
    func request(_ kind: PermissionKind) async throws -> PermissionStatus { .granted }
    func openSettings() {}
}

private actor FailsFirstPlayback: PlaybackAdapter {
    private var failed = false
    private var value: PlaybackProjection?
    func play(noteID: NoteID, url: URL) throws -> PlaybackProjection {
        if !failed { failed = true; throw NSError(domain: "AudioPlayer", code: 1) }
        let next = PlaybackProjection(noteID: noteID, isPlaying: true, elapsedSeconds: 0, durationSeconds: 2)
        value = next; return next
    }
    func stop() { value = nil }
    func snapshot() -> PlaybackProjection? { value }
}

private final class RecoveryClaimGate: @unchecked Sendable {
    let entered: XCTestExpectation
    let cancelled: XCTestExpectation
    private let condition = NSCondition()
    private var released = false
    private var started = false
    init(entered: XCTestExpectation, cancelled: XCTestExpectation) { self.entered = entered; self.cancelled = cancelled }
    func wait() throws {
        condition.lock()
        defer { condition.unlock() }
        if started { return }
        started = true
        entered.fulfill()
        var reported = false
        while !released {
            if Task.isCancelled, !reported { cancelled.fulfill(); reported = true }
            _ = condition.wait(until: Date().addingTimeInterval(0.01))
        }
        try Task.checkCancellation()
    }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
}

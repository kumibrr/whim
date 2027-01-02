import Foundation
import XCTest
import GRDB
@testable import WhimCore

final class ConnectivityMergeTests: XCTestCase {
    func testLateReadableFileCannotAttributeItsSaveFailureToANewerRequestDuringImportOrRecovery() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Late file",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let merge = try h.merge()
        _ = try await merge.apply(.init(payload: .noteMetadata(metadata)))
        try await merge.retryAudio(metadata.id)
        let firstValue = try await h.store.note(id: metadata.id)
        let first = try XCTUnwrap(firstValue)
        let oldID = try XCTUnwrap(first.audioSynchronization?.requestID)
        try await merge.retryAudio(metadata.id) // supersede A with B
        let newerValue = try await h.store.note(id: metadata.id)
        let newer = try XCTUnwrap(newerValue)
        let newerID = try XCTUnwrap(newer.audioSynchronization?.requestID)
        _ = try await merge.apply(.init(payload: .audioUnavailable(.init(noteID: metadata.id,
            requestID: newerID, reason: "missingAudio"))))
        let acceptedValue = try await h.store.note(id: metadata.id)
        let accepted = try XCTUnwrap(acceptedValue)
        let failing = try ConnectivityMergeService(store: h.store, files: FailingSyncDurabilityFiles(base: h.files),
            databaseURL: h.root.appendingPathComponent("whim.sqlite"), root: h.root.appendingPathComponent("Peer"), device: .iphone)
        let late = ConnectivityEnvelope(payload: .noteMetadata(.init(first, audioRequestID: oldID)))
        for recovering in [false, true] {
            do {
                if recovering { try await failing.recover() }
                else { _ = try await failing.receiveFile(at: h.fixture, metadata: late) }
                XCTFail("Expected the original durability error")
            } catch {
                XCTAssertEqual((error as NSError).domain, NSPOSIXErrorDomain)
                XCTAssertEqual((error as NSError).code, Int(POSIXErrorCode.ENOSPC.rawValue))
            }
            let current = try await h.store.note(id: metadata.id)
            XCTAssertEqual(current?.audioSynchronization, accepted.audioSynchronization)
            XCTAssertEqual(current?.audioSynchronizationRetries, accepted.audioSynchronizationRetries)
            XCTAssertTrue(FileManager.default.fileExists(atPath: try h.pendingAudio(metadata.id).path))
        }
    }

    func testWatchSourceChecksReportOnlyObservedReasonsToThePhoneProjection() async throws {
        for reason in ["missingNote", "missingAudio", "unreadableAudio", "expiredAudio", "sourceNotReady"] {
            let watch = try SyncHarness(); defer { watch.remove() }
            let phone = try SyncHarness(); defer { phone.remove() }
            let outgoing = SyncTransport(); outgoing.active = true
            let incoming = SyncTransport(); incoming.active = true
            let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Source",
                titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
                captureOutcome: .completed, requiresReview: false)
            let source = watch.files.audioURL(for: metadata.id)
            if reason != "missingNote" {
                if reason == "sourceNotReady" {
                    _ = try await watch.store.savePendingPeerNote(metadata.finalized(audioURL: source))
                } else {
                    _ = try await watch.store.saveFinalized(metadata.finalized(audioURL: source))
                    if reason == "unreadableAudio" { try Data("unreadable".utf8).write(to: source) }
                    if reason == "expiredAudio" {
                        _ = try await watch.store.apply(.receipt(.init(attemptID: AttemptID(), noteID: metadata.id,
                            receivedAt: Date(), statusCode: 204)), to: metadata.id)
                        _ = try await watch.store.markAudioExpired(noteID: metadata.id, at: Date())
                    }
                }
            }
            let sender = try watch.merge(transport: outgoing, device: .appleWatch)
            let receiver = try phone.merge(transport: incoming)
            _ = try await receiver.apply(.init(payload: .noteMetadata(metadata)))
            try await receiver.retryAudio(metadata.id)
            let request = try XCTUnwrap(incoming.audioRequests.last)
            _ = try await sender.apply(.init(messageID: request.requestID, payload: .audioRequest(request)))
            try await sender.flush()
            let reply = try XCTUnwrap(outgoing.sent.last { if case .audioUnavailable = $0.payload { true } else { false } })
            _ = try await receiver.apply(reply)
            let note = try await phone.store.note(id: metadata.id)
            XCTAssertEqual(try failureFacts(XCTUnwrap(note))["reason"] as? String, reason)
        }
    }

    func testLocalSaveFailurePreservesPrimaryErrorFilesAndTransferBudgetEvenIfDiagnosticsCannotSave() async throws {
        for rejectDiagnostics in [false, true] {
            let h = try SyncHarness(); defer { h.remove() }
            let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Private",
                titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
                captureOutcome: .completed, requiresReview: false)
            let files = FailingSyncDurabilityFiles(base: h.files)
            let merge = try ConnectivityMergeService(store: h.store, files: files,
                databaseURL: h.root.appendingPathComponent("whim.sqlite"), root: h.root.appendingPathComponent("Peer"), device: .iphone)
            _ = try await merge.apply(.init(payload: .noteMetadata(metadata)))
            if !rejectDiagnostics { try await merge.retryAudio(metadata.id) }
            let beforeValue = try await h.store.note(id: metadata.id)
            let before = try XCTUnwrap(beforeValue)
            let response = NoteTransfer(before, audioRequestID: before.audioSynchronization?.requestID)
            if rejectDiagnostics {
                let db = try DatabaseQueue(path: h.root.appendingPathComponent("whim.sqlite").path)
                try await db.write { db in try db.execute(sql: "CREATE TRIGGER reject_diagnostics BEFORE UPDATE OF audio_synchronization ON notes BEGIN SELECT RAISE(ABORT, 'fixture storage failure'); END") }
            }
            do {
                _ = try await merge.receiveFile(at: h.fixture, metadata: .init(payload: .noteMetadata(response)))
                XCTFail("Expected the filesystem error")
            } catch {
                XCTAssertEqual((error as NSError).domain, NSPOSIXErrorDomain)
                XCTAssertEqual((error as NSError).code, Int(POSIXErrorCode.ENOSPC.rawValue))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: try h.pendingAudio(metadata.id).path))
            let note = try await h.store.note(id: metadata.id)
            let projection = try XCTUnwrap(note)
            XCTAssertEqual(projection.audioSynchronization?.transferCount, 1)
            XCTAssertEqual(projection.audioSynchronizationRetries?.count ?? 0, rejectDiagnostics ? 0 : 1)
            if !rejectDiagnostics {
                let facts = try failureFacts(projection)
                XCTAssertEqual(facts["reason"] as? String, "localSaveFailed")
                XCTAssertEqual((facts["systemError"] as? [String: Any])?["code"] as? Int, Int(POSIXErrorCode.ENOSPC.rawValue))
                XCTAssertFalse(String(decoding: try JSONEncoder().encode(NoteDetailProjection(note: projection)), as: UTF8.self).contains("token=secret"))
                try await merge.retryAudio(metadata.id)
                let retriedValue = try await h.store.note(id: metadata.id)
                let retried = try XCTUnwrap(retriedValue)
                XCTAssertNil(retried.audioSynchronization?.lastFailure)
                XCTAssertEqual(retried.audioSynchronizationRetries?.first?.failure?.reason, "localSaveFailed")
                XCTAssertEqual(retried.audioSynchronizationRetries?.first?.outcome, .superseded)

            }
        }
    }

    func testAudioFailureFactsSurviveRestartIgnoreStaleRepliesAndRemainInRetryHistory() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let transport = SyncTransport(); transport.active = true
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Private title",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let merge = try h.merge(transport: transport)
        _ = try await merge.apply(.init(payload: .noteMetadata(metadata)))
        let bad = h.root.appendingPathComponent("bad.m4a")
        try Data("unreadable".utf8).write(to: bad)
        _ = try await merge.receiveFile(at: bad, metadata: .init(payload: .noteMetadata(metadata)))
        try await merge.flush()
        let first = try await h.store.note(id: metadata.id)
        XCTAssertEqual(try failureFacts(XCTUnwrap(first))["reason"] as? String, "unreadableReceivedAudio")
        let request = try XCTUnwrap(transport.audioRequests.last)
        let unavailable = ConnectivityEnvelope(payload: .audioUnavailable(.init(noteID: metadata.id, requestID: request.requestID)))
        _ = try await merge.apply(unavailable)
        let reopened = try SQLiteWhimStore.open(at: h.root.appendingPathComponent("whim.sqlite"))
        let persistedValue = try await reopened.note(id: metadata.id)
        let persisted = try XCTUnwrap(persistedValue)
        let projection = try detailFacts(persisted)
        let failure = try failureFacts(persisted)
        XCTAssertEqual(failure["reason"] as? String, "sourceUnavailable")
        XCTAssertEqual(failure["requestID"] as? String, request.requestID.uuidString)
        XCTAssertNotNil(failure["observedAt"])
        let history = try XCTUnwrap(projection["audioSynchronizationRetries"] as? [[String: Any]])
        XCTAssertEqual((history.first?["failure"] as? [String: Any])?["reason"] as? String, "sourceUnavailable")
        XCTAssertNotNil(history.first?["completedAt"])
        _ = try await merge.apply(.init(payload: unavailable.payload)) // same response with a different envelope ID
        let duplicateValue = try await h.store.note(id: metadata.id)
        let duplicate = try XCTUnwrap(duplicateValue)
        XCTAssertEqual(duplicate.audioSynchronization, persisted.audioSynchronization)
        XCTAssertEqual(duplicate.audioSynchronizationRetries, persisted.audioSynchronizationRetries)
        try await merge.retryAudio(metadata.id)
        _ = try await merge.apply(.init(payload: unavailable.payload))
        let freshValue = try await h.store.note(id: metadata.id)
        let fresh = try XCTUnwrap(freshValue)
        XCTAssertNil((try detailFacts(fresh)["audioSynchronization"] as? [String: Any])?["lastFailure"])
        XCTAssertEqual(fresh.audioSynchronizationRetries?.first, persisted.audioSynchronizationRetries?.first)
    }

    private func detailFacts(_ note: Note) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(NoteDetailProjection(note: note))) as? [String: Any])
    }
    private func failureFacts(_ note: Note) throws -> [String: Any] {
        let state = try XCTUnwrap(try detailFacts(note)["audioSynchronization"] as? [String: Any])
        return try XCTUnwrap(state["lastFailure"] as? [String: Any])
    }

    func testManualRetrySupersedesAnOfflineRequestWithoutRecordingAFailure() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let transport = SyncTransport(); transport.active = true; transport.available = false
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Waiting for Watch",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let merge = try h.merge(transport: transport)
        _ = try await merge.apply(.init(payload: .noteMetadata(metadata)))
        try await merge.retryAudio(metadata.id)
        let waiting = try await h.store.note(id: metadata.id)
        XCTAssertEqual(waiting?.audioSynchronizationRetries?.map(\.outcome), [.waiting])
        try await merge.recover()
        try await merge.retryAudio(metadata.id)
        let replaced = try await h.store.note(id: metadata.id)
        XCTAssertEqual(replaced?.audioSynchronizationRetries?.map(\.outcome), [.superseded, .waiting])
        XCTAssertEqual(replaced?.audioSynchronization?.transferCount, 1)
    }

    func testLegacyAcceptedTransferDoesNotBecomeANewRetentionHoldOnUpgrade() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let transport = SyncTransport(); transport.active = true
        let id = NoteID()
        let source = h.files.audioURL(for: id)
        try FileManager.default.copyItem(at: h.fixture, to: source)
        _ = try await h.store.saveFinalized(.init(id: id, recordingSessionID: RecordingSessionID(),
            title: "Already accepted", titleSource: .timestamp, createdAt: Date(), duration: 1,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false, audioURL: source))
        let prior = try h.merge(transport: transport, device: .appleWatch)
        try await prior.queueNote(id)
        let accepted = try XCTUnwrap(transport.fileEnvelopes.first)
        _ = try await prior.apply(.init(payload: .acknowledgement(.durable(accepted.messageID))))
        // Older builds persist accepted file transfers but have no independent hold table.
        let legacy = try DatabaseQueue(path: h.root.appendingPathComponent("whim.sqlite").path)
        try await legacy.write { db in try db.execute(sql: "DROP TABLE peer_audio_handoffs") }
        let upgraded = try h.merge(transport: transport, device: .appleWatch)
        try await upgraded.queueNote(id)
        let pending = try await upgraded.pendingAudioNoteIDs()
        XCTAssertTrue(pending.isEmpty, "Upgrading cannot undo an already accepted handoff")
    }

    func testUnreadableSourceHandoffHoldIsRemovedByDeleteOrReset() async throws {
        for reset in [false, true] {
            let h = try SyncHarness(); defer { h.remove() }
            let id = NoteID()
            let source = h.files.audioURL(for: id)
            try Data("unreadable source".utf8).write(to: source)
            _ = try await h.store.saveFinalized(.init(id: id, recordingSessionID: RecordingSessionID(),
                title: "Pending handoff", titleSource: .timestamp, createdAt: Date(), duration: 1,
                source: .appleWatch, captureOutcome: .completed, requiresReview: false, audioURL: source))
            let watch = try h.merge(device: .appleWatch)
            try await watch.queueNote(id)
            let before = try await watch.pendingAudioNoteIDs()
            XCTAssertEqual(before, [id])
            if reset { _ = try await watch.apply(watch.prepareReset()) }
            else { try await h.store.delete(noteID: id); try await watch.queueDeletion(id) }
            let after = try await watch.pendingAudioNoteIDs()
            XCTAssertTrue(after.isEmpty)
        }
    }

    func testSuspendedMetadataSnapshotCannotRetireANewManualRequest() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let transport = SyncTransport(); transport.active = true; transport.available = false
        let commands = try h.merge(transport: transport)
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Concurrent metadata",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        _ = try await h.store.savePendingPeerNote(metadata.finalized(audioURL: h.files.audioURL(for: metadata.id)))
        let paused = expectation(description: "Another process suspends after its real SQLite snapshot")
        let scheduling = PausingSynchronizationStore(base: h.store, paused: paused)
        defer { Task { await scheduling.resume() } }
        let incoming = try ConnectivityMergeService(store: scheduling, files: h.files, databaseURL: h.root.appendingPathComponent("whim.sqlite"),
            root: h.root.appendingPathComponent("Peer"), device: .iphone, transport: transport)
        let importTask = Task { try await incoming.apply(.init(payload: .noteMetadata(metadata))) }
        await fulfillment(of: [paused], timeout: 2)
        try await commands.retryAudio(metadata.id)
        await scheduling.resume()
        _ = try await importTask.value
        transport.available = true
        try await commands.activated()
        XCTAssertEqual(transport.audioRequests.count, 1, "A stale SQLite snapshot cannot retire a newer request")
    }

    func testValidResendRepairsARejectedFileBeforeOrdinaryMetadataArrives() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let transport = SyncTransport(); transport.active = true
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "File before control",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let corrupted = h.root.appendingPathComponent("corrupt.m4a")
        try Data("broken".utf8).write(to: corrupted)
        let merge = try h.merge(transport: transport)
        _ = try await merge.receiveFile(at: corrupted, metadata: .init(payload: .noteMetadata(metadata)))
        try await merge.flush()
        let request = try XCTUnwrap(transport.audioRequests.last)
        let reply = ConnectivityEnvelope(payload: .noteMetadata(.init(id: metadata.id,
            recordingSessionID: metadata.recordingSessionID, title: metadata.title, titleSource: metadata.titleSource,
            createdAt: metadata.createdAt, duration: metadata.duration, source: metadata.source,
            captureOutcome: metadata.captureOutcome, requiresReview: false, audioRequestID: request.requestID)))
        _ = try await merge.receiveFile(at: h.fixture, metadata: reply)
        let repaired = try await h.store.listNotes(filter: .all).first
        XCTAssertNil(repaired?.audioSynchronization)
        XCTAssertTrue(try XCTUnwrap(repaired).hasLocalAudio)
        _ = try await merge.apply(.init(payload: .noteMetadata(metadata)))
        let later = try await h.store.listNotes(filter: .all)
        XCTAssertEqual(later.count, 1)
        XCTAssertEqual(later.first?.id, metadata.id)
    }

    func testRecoveringRejectedFileNeverAcknowledgesAudioOrReleasesWatchSource() async throws {
        let phone = try SyncHarness(); defer { phone.remove() }
        let watch = try SyncHarness(); defer { watch.remove() }
        let outgoing = SyncTransport(); outgoing.active = true
        let incoming = SyncTransport(); incoming.active = true
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Keep the source",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let source = watch.files.audioURL(for: metadata.id)
        try FileManager.default.copyItem(at: watch.fixture, to: source)
        _ = try await watch.store.saveFinalized(metadata.finalized(audioURL: source))
        let sender = try watch.merge(transport: outgoing, device: .appleWatch)
        try await sender.queueNote(metadata.id)
        let fileEnvelope = try XCTUnwrap(outgoing.fileEnvelopes.first)
        let corrupted = phone.root.appendingPathComponent("corrupt.m4a")
        try Data("broken audio".utf8).write(to: corrupted)
        _ = try await phone.merge(transport: incoming).receiveFile(at: corrupted, metadata: fileEnvelope)
        let restarted = try phone.merge(transport: incoming)
        try await restarted.recover()
        try await restarted.flush()
        XCTAssertFalse(incoming.sent.contains { $0.payload == .acknowledgement(.durable(fileEnvelope.messageID)) })
        for message in incoming.sent {
            if case .acknowledgement = message.payload { _ = try await sender.apply(message) }
        }
        let held = try await sender.pendingAudioNoteIDs()
        XCTAssertEqual(held, [metadata.id])
        let note = try await phone.store.note(id: metadata.id)
        XCTAssertFalse(try XCTUnwrap(note).isDeliveryEligible)
    }

    func testInitialUnavailableWatchSourceStartsBoundedRepairEvenWhenFailurePrecedesMetadata() async throws {
        for failureFirst in [false, true] {
            let phone = try SyncHarness(); defer { phone.remove() }
            let watch = try SyncHarness(); defer { watch.remove() }
            let outgoing = SyncTransport(); outgoing.active = true
            let incoming = SyncTransport(); incoming.active = true
            let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Source went missing",
                titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
                captureOutcome: .completed, requiresReview: false)
            let source = watch.files.audioURL(for: metadata.id)
            try FileManager.default.copyItem(at: watch.fixture, to: source)
            _ = try await watch.store.saveFinalized(metadata.finalized(audioURL: source))
            try FileManager.default.removeItem(at: source)
            try await watch.merge(transport: outgoing, device: .appleWatch).queueNote(metadata.id)
            let failure = outgoing.sent.first { if case .audioUnavailable = $0.payload { true } else { false } }
            XCTAssertNotNil(failure, "Initial handoff reports unavailable audio rather than waiting indefinitely")
            guard let failure else { continue }
            let control = try XCTUnwrap(outgoing.sent.first { if case .noteMetadata = $0.payload { true } else { false } })
            let receiver = try phone.merge(transport: incoming)
            for message in failureFirst ? [failure, control] : [control, failure] { _ = try await receiver.apply(message) }
            try await receiver.flush()
            let pending = try await phone.store.note(id: metadata.id)
            XCTAssertEqual(pending?.audioSynchronization?.status, .retrying)
            XCTAssertEqual(pending?.audioSynchronization?.transferCount, 2)
            XCTAssertEqual(incoming.audioRequests.count, 1)
        }
    }

    func testUnavailableWatchAudioRespondsAndExhaustsThreeTransfersWhileOfflineDoesNot() async throws {
        for missing in [false, true] {
            let phone = try SyncHarness(); defer { phone.remove() }
            let watch = try SyncHarness(); defer { watch.remove() }
            let phoneTransport = SyncTransport(); phoneTransport.available = false
            let watchTransport = SyncTransport(); watchTransport.active = true
            let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Unavailable source",
                titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
                captureOutcome: .completed, requiresReview: false)
            let source = watch.files.audioURL(for: metadata.id)
            try FileManager.default.copyItem(at: watch.fixture, to: source)
            _ = try await watch.store.saveFinalized(metadata.finalized(audioURL: source))
            if missing { try FileManager.default.removeItem(at: source) } else { try watch.truncate(source) }
            let sender = try watch.merge(transport: watchTransport, device: .appleWatch)
            let receiver = try phone.merge(transport: phoneTransport)
            _ = try await receiver.apply(.init(payload: .noteMetadata(metadata)))
            try await receiver.retryAudio(metadata.id)
            try await receiver.recover()
            try await receiver.activated()
            let offline = try await phone.store.note(id: metadata.id)
            XCTAssertEqual(offline?.audioSynchronization?.transferCount, 1)
            XCTAssertTrue(phoneTransport.audioRequests.isEmpty)

            phoneTransport.active = true; phoneTransport.available = true
            try await receiver.activated()
            var lastUnavailable: ConnectivityEnvelope?
            for _ in 1...3 {
                let request = try XCTUnwrap(phoneTransport.sent.last { if case .audioRequest = $0.payload { true } else { false } })
                _ = try await sender.apply(request)
                try await sender.flush()
                let reply = try XCTUnwrap(watchTransport.sent.last { if case .audioUnavailable = $0.payload { true } else { false } })
                guard case .audioUnavailable(let unavailable) = reply.payload else { return XCTFail("Expected unavailable response") }
                XCTAssertEqual(unavailable.requestID, request.messageID)
                _ = try await receiver.apply(reply)
                try await receiver.flush()
                lastUnavailable = reply
            }
            let failed = try await phone.store.note(id: metadata.id)
            XCTAssertEqual(failed?.audioSynchronization?.status, .failed)
            XCTAssertEqual(failed?.audioSynchronization?.transferCount, 3)
            XCTAssertEqual(phoneTransport.audioRequests.count, 3, "Manual sync starts a fresh three-transfer cycle")
            XCTAssertTrue(watchTransport.files.isEmpty)

            try await receiver.retryAudio(metadata.id)
            _ = try await receiver.apply(.init(payload: try XCTUnwrap(lastUnavailable).payload))
            let fresh = try await phone.store.note(id: metadata.id)
            XCTAssertEqual(fresh?.audioSynchronization?.status, .retrying)
            XCTAssertEqual(fresh?.audioSynchronization?.transferCount, 1, "Old-cycle replies cannot consume a fresh cycle")
        }
    }

    func testConcurrentDuplicateFailuresAdvanceOnlyOneSynchronizationRetry() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Concurrent replies",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        _ = try await h.store.savePendingPeerNote(metadata.finalized(audioURL: h.files.audioURL(for: metadata.id)))
        var synchronization = AudioSynchronization(status: .retrying, transferCount: 2)
        let requestID = UUID(); synchronization.requestID = requestID
        try await h.store.setAudioSynchronization(synchronization, noteID: metadata.id)
        let transport = SyncTransport(); transport.active = true
        let merge = try h.merge(transport: transport)
        let reply = ConnectivityEnvelope(payload: .audioUnavailable(.init(noteID: metadata.id, requestID: requestID)))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { _ = try await merge.apply(reply) } }
            try await group.waitForAll()
        }
        try await merge.flush()
        let note = try await h.store.note(id: metadata.id)
        XCTAssertEqual(note?.audioSynchronization?.transferCount, 3)
        XCTAssertEqual(transport.audioRequests.count, 1, "Duplicate concurrent replies cannot create competing resends")
    }

    func testWatchResendsRequestedAudioAndReleasesHandoffOnlyAfterValidAcceptance() async throws {
        let phone = try SyncHarness(); defer { phone.remove() }
        let watch = try SyncHarness(); defer { watch.remove() }
        let phoneTransport = SyncTransport(); phoneTransport.active = true
        let watchTransport = SyncTransport(); watchTransport.active = true
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Repair me",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let source = watch.files.audioURL(for: metadata.id)
        try FileManager.default.copyItem(at: watch.fixture, to: source)
        _ = try await watch.store.saveFinalized(metadata.finalized(audioURL: source))
        let sender = try watch.merge(transport: watchTransport, device: .appleWatch)
        let receiver = try phone.merge(transport: phoneTransport)
        try await sender.queueNote(metadata.id)
        let initial = try XCTUnwrap(watchTransport.fileEnvelopes.first)
        _ = try await receiver.apply(.init(payload: .noteMetadata(metadata)))
        let corrupt = phone.root.appendingPathComponent("corrupt.m4a")
        try Data("broken".utf8).write(to: corrupt)
        _ = try await receiver.receiveFile(at: corrupt, metadata: initial)
        try await receiver.flush()
        let held = try await sender.pendingAudioNoteIDs()
        XCTAssertEqual(held, [metadata.id], "Corrupt audio is never acknowledged as a durable handoff")

        let request = try XCTUnwrap(phoneTransport.sent.last { if case .audioRequest = $0.payload { true } else { false } })
        _ = try await sender.apply(request)
        try await sender.flush()
        XCTAssertEqual(watchTransport.fileEnvelopes.count, 2)
        let reply = try XCTUnwrap(watchTransport.fileEnvelopes.last)
        guard case .noteMetadata(let response) = reply.payload else { return XCTFail("Expected file metadata") }
        XCTAssertEqual(try XCTUnwrap(response.audioRequestID), request.messageID)
        _ = try await receiver.receiveFile(at: source, metadata: reply)
        try await receiver.flush()
        let repaired = try await phone.store.note(id: metadata.id)
        XCTAssertNil(repaired?.audioSynchronization)
        XCTAssertNil(phone.files.audioError(at: try XCTUnwrap(repaired).audioURL))
        for message in phoneTransport.sent { _ = try await sender.apply(message) }
        let remaining = try await sender.pendingAudioNoteIDs()
        XCTAssertTrue(remaining.isEmpty, "A valid durable copy releases both original and repair transfers")
    }

    func testIncomingValidationIsDiscardedWhenTheFileIsReplacedBeforeImport() async throws {
        let h = try SyncHarness()
        defer { h.remove() }
        let transport = SyncTransport()
        transport.active = true
        let merge = try h.merge(transport: transport)
        let id = NoteID()
        let envelope = ConnectivityEnvelope(payload: .noteMetadata(.init(id: id, recordingSessionID: .init(),
            title: "Watch Note", titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)))
        _ = try await merge.apply(envelope)
        let incoming = h.root.appendingPathComponent("incoming.m4a")
        try FileManager.default.copyItem(at: h.fixture, to: incoming)
        let checked = await merge.validateReceivedAudio(at: incoming, metadata: envelope)
        let validation = try XCTUnwrap(checked)
        XCTAssertNil(validation.error)

        let attributes = try incoming.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        try Data(repeating: 0, count: XCTUnwrap(attributes.fileSize)).write(to: incoming, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: XCTUnwrap(attributes.contentModificationDate)],
                                              ofItemAtPath: incoming.path)

        _ = try await merge.receiveFile(at: incoming, metadata: envelope, validation: validation)
        try await merge.flush()
        XCTAssertFalse(transport.sent.contains { $0.payload == .acknowledgement(.audio(id)) })
        let note = try await h.store.note(id: id)
        XCTAssertNotNil(note?.audioSynchronization)
        XCTAssertFalse(FileManager.default.fileExists(atPath: h.files.audioURL(for: id).path))
    }

    func testThreeCorruptTransfersFailSynchronizationWithoutRegressingWatchReceipt() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let transport = SyncTransport(); transport.active = true
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Sent on Watch",
            titleSource: .timestamp, createdAt: Date(), duration: 10, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let original = ConnectivityEnvelope(payload: .noteMetadata(metadata))
        let corrupted = h.root.appendingPathComponent("corrupt.m4a")
        try Data("not playable audio".utf8).write(to: corrupted)
        let first = try h.merge(transport: transport)
        _ = try await first.apply(original)
        _ = try await first.apply(.init(payload: .receipt(.init(attemptID: AttemptID(), noteID: metadata.id,
            receivedAt: Date(), statusCode: 204))))
        _ = try await first.receiveFile(at: corrupted, metadata: original)
        try await first.flush()

        for retry in 1...2 {
            let request = try XCTUnwrap(transport.audioRequests.last)
            let reply = ConnectivityEnvelope(payload: .noteMetadata(.init(id: metadata.id,
                recordingSessionID: metadata.recordingSessionID, title: metadata.title, titleSource: metadata.titleSource,
                createdAt: metadata.createdAt, duration: metadata.duration, source: metadata.source,
                captureOutcome: metadata.captureOutcome, requiresReview: false, audioRequestID: request.requestID)))
            let restarted = try h.merge(transport: transport)
            _ = try await restarted.receiveFile(at: corrupted, metadata: reply)
            _ = try await restarted.receiveFile(at: corrupted, metadata: reply) // duplicate OS callback
            try await restarted.recover()
            try await restarted.flush()
            let note = try await h.store.note(id: metadata.id)
            XCTAssertEqual(note?.audioSynchronization?.transferCount, min(3, retry + 2))
            XCTAssertEqual(note?.audioSynchronization?.status, retry == 2 ? .failed : .retrying)
            XCTAssertEqual(note?.delivery.status, .sent)
        }
        XCTAssertEqual(transport.audioRequests.count, 2, "The initial corrupt transfer plus two resends exhausts the cycle")
        let exhausted = try h.merge(transport: transport)
        try await exhausted.recover()
        try await exhausted.activated()
        XCTAssertEqual(transport.audioRequests.count, 2, "Relaunch cannot revive exhausted resend requests")
        let summary = try await h.store.listNotes(filter: .all).first
        XCTAssertEqual(summary?.status, .sent)
        XCTAssertFalse(try XCTUnwrap(summary).hasLocalAudio)

        // Retry history is a presentation contract, independent of webhook Attempts.
        func retryOutcomes(_ note: Note) throws -> [String]? {
            let encoded = try JSONEncoder().encode(NoteDetailProjection(note: note))
            let detail = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            return (detail["audioSynchronizationRetries"] as? [[String: Any]])?
                .compactMap { $0["outcome"] as? String }
        }
        let failedNote = try await h.store.note(id: metadata.id)
        XCTAssertEqual(try retryOutcomes(XCTUnwrap(failedNote)), ["failed", "failed"])
        XCTAssertEqual(failedNote?.audioSynchronization?.lastFailure?.reason, "unreadableReceivedAudio")
        XCTAssertEqual(failedNote?.audioSynchronizationRetries?.compactMap { $0.failure?.reason },
            ["unreadableReceivedAudio", "unreadableReceivedAudio"])
        try await exhausted.retryAudio(metadata.id)
        let retryingNote = try await h.store.note(id: metadata.id)
        XCTAssertEqual(try retryOutcomes(XCTUnwrap(retryingNote)), ["failed", "failed", "waiting"])
        XCTAssertNil(retryingNote?.audioSynchronization?.lastFailure)
        let request = try XCTUnwrap(transport.audioRequests.last)
        let validReply = ConnectivityEnvelope(payload: .noteMetadata(.init(id: metadata.id,
            recordingSessionID: metadata.recordingSessionID, title: metadata.title, titleSource: metadata.titleSource,
            createdAt: metadata.createdAt, duration: metadata.duration, source: metadata.source,
            captureOutcome: metadata.captureOutcome, requiresReview: false, audioRequestID: request.requestID)))
        _ = try await exhausted.receiveFile(at: h.fixture, metadata: validReply)
        let reopened = try SQLiteWhimStore.open(at: h.root.appendingPathComponent("whim.sqlite"))
        let repairedNote = try await reopened.note(id: metadata.id)
        XCTAssertNil(repairedNote?.audioSynchronization)
        XCTAssertEqual(try retryOutcomes(XCTUnwrap(repairedNote)), ["failed", "failed", "synced"])
        XCTAssertEqual(repairedNote?.audioSynchronizationRetries?.compactMap { $0.failure?.reason },
            ["unreadableReceivedAudio", "unreadableReceivedAudio"])
        XCTAssertEqual(repairedNote?.audioSynchronizationRetries?.compactMap(\.completedAt).count, 3)
        XCTAssertEqual(repairedNote?.delivery.status, .sent)
    }

    func testAudioRepairRecoveryIgnoresUnrelatedHistoryRows() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: .init(), recordingSessionID: .init(), title: "Watch audio to repair",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let archived = NoteTransfer(id: .init(), recordingSessionID: .init(), title: "Archived Note",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .iphone,
            captureOutcome: .completed, requiresReview: false)
        _ = try await h.store.saveFinalized(archived.finalized(audioURL: h.files.audioURL(for: archived.id)))
        let invalidFile = h.root.appendingPathComponent("invalid.m4a")
        try Data("Invalid audio".utf8).write(to: invalidFile)
        _ = try await h.merge().receiveFile(at: invalidFile, metadata: .init(payload: .noteMetadata(metadata)))
        let pending = try await h.store.note(id: metadata.id)
        let requestID = try XCTUnwrap(pending?.audioSynchronization?.requestID)

        let databaseURL = h.root.appendingPathComponent("whim.sqlite")
        let db = try DatabaseQueue(path: databaseURL.path)
        try await db.write { db in
            try db.execute(sql: "DELETE FROM peer_outbox")
            try db.execute(sql: "UPDATE notes SET metadata = ? WHERE id = ?",
                arguments: [Data("Invalid unrelated Note metadata".utf8), archived.id.rawValue.uuidString])
            try db.execute(sql: "DROP INDEX IF EXISTS notes_pending_audio_sync")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v10-pending-audio-sync-index'")
        }

        let reopened = try SQLiteWhimStore.open(at: databaseURL)
        let transport = SyncTransport(); transport.active = true
        let peer = try ConnectivityMergeService(store: reopened, files: h.files, databaseURL: databaseURL,
            root: h.root.appendingPathComponent("Peer"), device: .iphone, transport: transport)
        try await peer.recoverPreparedState()
        try await peer.flush()
        XCTAssertEqual(transport.audioRequests, [AudioTransferRequest(noteID: metadata.id, requestID: requestID)])
        let repaired = try await reopened.note(id: metadata.id)
        XCTAssertEqual(repaired?.audioSynchronization, pending?.audioSynchronization)

        let upgraded = try DatabaseQueue(path: databaseURL.path)
        let plan: [String] = try await upgraded.read { db in
            try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT id FROM notes WHERE audio_synchronization IS NOT NULL ORDER BY created_at DESC, id ASC")
                .map { $0["detail"] as String }
        }
        XCTAssertTrue(plan.contains { $0.contains("USING INDEX notes_pending_audio_sync") }, plan.joined(separator: "\n"))
    }

    func testCorruptPendingAudioRequestsRepairWithoutConsumingRetriesOnRecovery() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Interrupted transfer",
            titleSource: .timestamp, createdAt: Date(), duration: 10, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
        _ = try await h.merge().receiveFile(at: h.fixture, metadata: envelope)
        try h.truncate(try h.pendingAudio(metadata.id))
        let transport = SyncTransport(); transport.active = true
        func merge() throws -> ConnectivityMergeService { try h.merge(transport: transport) }
        _ = try await merge().apply(envelope)
        try await merge().recover()
        try await merge().recover()
        try await merge().flush()

        let note = try await h.store.note(id: metadata.id)
        XCTAssertEqual(note?.audioSynchronization?.status, .retrying)
        XCTAssertEqual(note?.audioSynchronization?.transferCount, 2)
        let requests = transport.sent.compactMap { envelope -> AudioTransferRequest? in
            if case .audioRequest(let request) = envelope.payload { return request }; return nil
        }
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.noteID, metadata.id)
    }

    func testWatchMetadataCreatesVisibleUnplayableNoteBeforeAudioArrives() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "On the way",
            titleSource: .timestamp, createdAt: Date(), duration: 10, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        _ = try await h.merge().apply(.init(payload: .noteMetadata(metadata)))

        let notes = try await h.store.listNotes(filter: .all)
        XCTAssertEqual(notes.count, 1, "Watch metadata is visible even before local audio exists")
        guard let summary = notes.first else { return }
        XCTAssertEqual(summary.id, metadata.id)
        XCTAssertFalse(summary.hasLocalAudio)
        let note = try await h.store.note(id: metadata.id)
        XCTAssertFalse(try XCTUnwrap(note).isDeliveryEligible)
        try await h.merge().recover()
        let afterRestart = try await h.store.listNotes(filter: .all)
        XCTAssertEqual(afterRestart, notes)
    }

    func testFlushReusesPublishedConfigurationUntilReactivation() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let credentials = SyncCredentials()
        let configuration = WebhookConfigurationService(store: h.store, credentials: credentials)
        _ = try await configuration.save(.init(endpoint: "https://example.com/whim"))
        let transport = SyncTransport(); transport.active = true
        let peer = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.root.appendingPathComponent("whim.sqlite"),
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: credentials, transport: transport)

        try await peer.flush()
        try await peer.flush()
        try await peer.flush()
        let routineReads = await credentials.readCount
        XCTAssertEqual(routineReads, 1)
        XCTAssertEqual(transport.contexts.count, 1)

        try await peer.activated()
        let activationReads = await credentials.readCount
        XCTAssertEqual(activationReads, 2)
        XCTAssertEqual(transport.contexts.count, 2)
    }

    func testSlowCredentialReadCannotReplaceANewerConfigurationContext() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let credentials = SyncCredentials()
        let configuration = WebhookConfigurationService(store: h.store, credentials: credentials)
        let time = Date(timeIntervalSince1970: 1_000)
        _ = try await configuration.save(.init(endpoint: "https://example.com/old"), now: time)
        let old = try await h.store.latestConfigurationRevision()
        let oldID = try XCTUnwrap(old?.id)
        let transport = SyncTransport(); transport.active = true
        let peer = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.root.appendingPathComponent("whim.sqlite"),
            root: h.root.appendingPathComponent("Peer"), device: .iphone, credentials: credentials, transport: transport)
        let entered = expectation(description: "The old revision's credential lookup is pending")
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        await credentials.suspendRead(of: oldID, entered: entered, gate: gate.stream)
        let olderFlush = Task { try await peer.flush() }
        await fulfillment(of: [entered], timeout: 1)

        _ = try await configuration.save(.init(endpoint: "https://example.com/new"), now: time.addingTimeInterval(1))
        try await peer.flush()
        gate.continuation.finish()
        try await olderFlush.value

        let paths = transport.contexts.compactMap { envelope -> String? in
            if case .configuration(let revision) = envelope.payload { return revision.endpoint.path }
            return nil
        }
        XCTAssertEqual(paths, ["/new"])
    }

    func testActivatedSessionWithoutCompanionDefersSyncUntilCompanionIsAvailable() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let credentials = SyncCredentials()
        let configuration = WebhookConfigurationService(store: h.store, credentials: credentials)
        _ = try await configuration.save(.init(endpoint: "https://example.com/whim"))
        let transport = SyncTransport(); transport.active = true; transport.available = false
        func merge() throws -> ConnectivityMergeService {
            try .init(store: h.store, files: h.files, databaseURL: h.root.appendingPathComponent("whim.sqlite"),
                root: h.root.appendingPathComponent("Peer"), device: .iphone,
                credentials: credentials, transport: transport)
        }
        let first = try merge()
        let id = NoteID()
        try await h.store.delete(noteID: id)
        try await first.queueDeletion(id)
        try await first.flush()
        XCTAssertTrue(transport.sent.isEmpty)
        XCTAssertTrue(transport.contexts.isEmpty)

        // Deferred work survives process exit and resumes when installation is observed.
        let restarted = try merge()
        transport.available = true
        try await restarted.activated()
        XCTAssertTrue(transport.sent.contains { $0.payload == .deletion(id) })
        XCTAssertEqual(transport.contexts.count, 1)
    }

    func testDestructiveRequestReplaysUntilAppliedAcknowledgementSurvivesCapture() async throws {
        for isReset in [false, true] {
            let source = try SyncHarness(); defer { source.remove() }
            let destination = try SyncHarness(); defer { destination.remove() }
            let outgoing = SyncTransport(); outgoing.active = true
            let incoming = SyncTransport(); incoming.active = true
            func sender() throws -> ConnectivityMergeService {
                try .init(store: source.store, files: source.files, databaseURL: source.root.appendingPathComponent("whim.sqlite"),
                    root: source.root.appendingPathComponent("Peer"), device: .iphone, transport: outgoing)
            }
            let receiver = try ConnectivityMergeService(store: destination.store, files: destination.files,
                databaseURL: destination.root.appendingPathComponent("whim.sqlite"), root: destination.root.appendingPathComponent("Peer"),
                device: .appleWatch, transport: incoming)
            let first = try sender()
            let id = NoteID()
            if isReset { let reset = try await first.prepareReset(); _ = try await first.apply(reset) }
            else { try await source.store.delete(noteID: id); try await first.queueDeletion(id) }
            try await first.flush()
            let payload: ConnectivityEnvelope.Payload = isReset ? .reset : .deletion(id)
            let request = try XCTUnwrap(outgoing.sent.first { $0.payload == payload })
            _ = try await receiver.apply(request); try await receiver.flush()
            let durable = try XCTUnwrap(incoming.sent.first { $0.payload == .acknowledgement(.durable(request.messageID)) })
            _ = try await first.apply(durable) // applied acknowledgement capture fails; only durable arrives
            let restarted = try sender()
            try await restarted.recover(); try await restarted.activated()
            XCTAssertEqual(outgoing.sent.filter { $0.messageID == request.messageID }.count, 2,
                "Destructive request stays replayable after durable-only acceptance")
            _ = try await receiver.apply(request); try await receiver.flush()
            let appliedPayload: ConnectivityEnvelope.Payload = isReset ? .acknowledgement(.reset(.appleWatch)) : .acknowledgement(.deletion(id, .appleWatch))
            let applied = try XCTUnwrap(incoming.sent.last { $0.payload == appliedPayload })
            _ = try await restarted.apply(applied)
            try await restarted.activated()
            XCTAssertEqual(outgoing.sent.filter { $0.messageID == request.messageID }.count, 2)
            if isReset {
                let status = try await restarted.status(); XCTAssertEqual(status.resetState, "synchronized")
            } else {
                let tombstone = try await source.store.deletions().first
                XCTAssertEqual(Set(tombstone?.acknowledgedEndpoints ?? []), [.iphone, .appleWatch])
            }
        }
    }

    func testTombstoneRecoversDeletionAfterOutboxWriteFails() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let transport = SyncTransport(); transport.active = true
        func merge() throws -> ConnectivityMergeService {
            try .init(store: h.store, files: h.files, databaseURL: h.root.appendingPathComponent("whim.sqlite"),
                root: h.root.appendingPathComponent("Peer"), device: .iphone, transport: transport)
        }
        let first = try merge()
        let id = NoteID()
        try await h.store.delete(noteID: id) // durable Delete before filesystem/outbox completion
        let injector = try DatabaseQueue(path: h.root.appendingPathComponent("whim.sqlite").path)
        try await injector.write { db in
            try db.execute(sql: "CREATE TRIGGER fail_peer_outbox BEFORE INSERT ON peer_outbox BEGIN SELECT RAISE(FAIL, 'disk write failure'); END")
        }
        do { try await first.queueDeletion(id); XCTFail("Expected outgoing intent persistence to fail") } catch {}
        try await injector.write { db in try db.execute(sql: "DROP TRIGGER fail_peer_outbox") }
        let restarted = try merge()
        try await restarted.recover()
        try await restarted.activated()
        XCTAssertTrue(transport.sent.contains { $0.payload == .deletion(id) }, "Durable tombstone reconstructs interrupted outgoing deletion")
    }

    func testNoteOutboxRollsBackTogetherAndRetriesInOrder() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let time = Date(timeIntervalSince1970: 1_000)
        let metadata = NoteTransfer(id: .init(), recordingSessionID: .init(), title: "Local Note",
            titleSource: .timestamp, createdAt: time, duration: 1, source: .iphone,
            captureOutcome: .completed, requiresReview: false)
        _ = try await h.store.saveFinalized(metadata.finalized(audioURL: h.files.audioURL(for: metadata.id)))
        let revision = ConfigurationRevision(id: .init(), changedAt: time,
            endpoint: .init(scheme: "https", host: "example.com", path: "/whim"))
        try await h.store.saveConfigurationRevision(revision)
        let attempt = Attempt(noteID: metadata.id, configurationRevisionID: revision.id, device: .iphone,
            endpoint: revision.endpoint, startedAt: time)
        _ = try await h.store.apply(.attemptStarted(attempt), to: metadata.id)
        let receipt = Receipt(attemptID: attempt.id, noteID: metadata.id, receivedAt: time, statusCode: 204)
        _ = try await h.store.apply(.receipt(receipt), to: metadata.id)

        let transport = SyncTransport(); transport.active = true
        let peer = try h.merge(transport: transport)
        let db = try DatabaseQueue(path: h.root.appendingPathComponent("whim.sqlite").path)
        try await db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_note_receipt BEFORE INSERT ON peer_outbox
                WHEN (SELECT COUNT(*) FROM peer_outbox) = 2
                BEGIN SELECT RAISE(FAIL, 'receipt append failed'); END
                """)
        }
        do {
            try await peer.queueNote(metadata.id)
            XCTFail("Expected the Receipt append to fail")
        } catch let error as DatabaseError {
            XCTAssertEqual(error.message, "receipt append failed")
        }
        let pendingRows = try await db.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM peer_outbox") }
        XCTAssertEqual(pendingRows, 0, "The Note and Attempt must roll back with the Receipt")
        XCTAssertTrue(transport.sent.isEmpty)

        try await db.write { db in try db.execute(sql: "DROP TRIGGER fail_note_receipt") }
        try await peer.queueNote(metadata.id)
        XCTAssertEqual(transport.sent.map(\.payload), [.noteMetadata(metadata), .attempt(.started(attempt)), .receipt(receipt)])
    }

    func testFlushHandsOverTheBacklogAsOneBatchAndKeepsWhatWasAcceptedBeforeAFailure() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let transport = SyncTransport()
        let merge = try h.merge(transport: transport)
        let journal = try ConnectivityJournal(databaseURL: h.root.appendingPathComponent("whim.sqlite"))
        try journal.enqueue((0..<4).map { _ in .init(envelope: .init(payload: .deletion(NoteID()))) })
        transport.active = true
        transport.transfersBeforeFailure = 2
        do { try await merge.flush(); XCTFail("The transport failure must reach the caller") } catch {}
        XCTAssertEqual(transport.sent.count, 2)

        transport.transfersBeforeFailure = nil
        try await merge.flush()
        XCTAssertEqual(transport.sent.count, 4, "Accepted messages are not sent again by an ordinary flush")
        XCTAssertEqual(Set(transport.sent.map(\.messageID)).count, 4)
        XCTAssertEqual(transport.batches, 2)
        try await merge.flush()
        XCTAssertEqual(transport.batches, 2, "An empty outbox does not read the system's queue")
    }

    func testResetRequestAndGenerationRollBackTogetherWhenOutboxWriteFails() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let merge = try h.merge()
        let injector = try DatabaseQueue(path: h.root.appendingPathComponent("whim.sqlite").path)
        try await injector.write { db in
            try db.execute(sql: "CREATE TRIGGER fail_peer_outbox BEFORE INSERT ON peer_outbox BEGIN SELECT RAISE(FAIL, 'disk write failure'); END")
        }
        do { _ = try await merge.prepareReset(); XCTFail("Expected reset request persistence to fail") } catch {}
        let generation = try await h.merge().generation()
        XCTAssertEqual(generation, .initial, "An unsent reset cannot advance a committed barrier")
        try await injector.write { db in try db.execute(sql: "DROP TRIGGER fail_peer_outbox") }
        let reset = try await merge.prepareReset()
        let transport = SyncTransport(); transport.active = true
        let restarted = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.root.appendingPathComponent("whim.sqlite"),
            root: h.root.appendingPathComponent("Peer"), device: .iphone, transport: transport)
        try await restarted.recover(); try await restarted.activated()
        XCTAssertTrue(transport.sent.contains { $0.messageID == reset.messageID && $0.payload == .reset })
    }

    func testDeletionAndResetReportPendingUntilPeerAcknowledgesAppliedState() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let transport = SyncTransport(); transport.active = true
        let merge = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.root.appendingPathComponent("whim.sqlite"),
            root: h.root.appendingPathComponent("Peer"), device: .iphone, transport: transport)
        let id = NoteID()
        _ = try await merge.apply(.init(payload: .deletion(id)))
        try await merge.flush()
        XCTAssertTrue(transport.sent.contains { if case .acknowledgement(.deletion(id, .iphone)) = $0.payload { true } else { false } })
        _ = try await merge.apply(.init(payload: .acknowledgement(.deletion(id, .appleWatch))))
        let tombstone = try await h.store.deletions().first
        XCTAssertEqual(Set(tombstone?.acknowledgedEndpoints ?? []), Set([.iphone, .appleWatch]))
        let reset = try await merge.prepareReset()
        _ = try await merge.apply(reset)
        try await merge.flush()
        let pending = try await merge.status()
        XCTAssertEqual(pending.resetState, "pending")
        _ = try await merge.apply(.init(generation: reset.generation, payload: .acknowledgement(.reset(.appleWatch))))
        let complete = try await merge.status()
        XCTAssertEqual(complete.resetState, "synchronized")
        XCTAssertNotNil(complete.lastSynchronizedAt)
    }

    func testFlushFindsPendingMessagesAndUpdatesTheirIDsInLegacyOutbox() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let databasePath = h.root.appendingPathComponent("whim.sqlite").path
        let db = try DatabaseQueue(path: databasePath)
        let pending = [ConnectivityEnvelope(payload: .deletion(NoteID())), ConnectivityEnvelope(payload: .deletion(NoteID()))]
        try await db.write { db in
            try db.execute(sql: "CREATE TABLE peer_outbox (key TEXT PRIMARY KEY, id TEXT NOT NULL, envelope BLOB NOT NULL, file TEXT, submitted INTEGER NOT NULL DEFAULT 0)")
            try db.execute(sql: """
                WITH RECURSIVE history(id) AS (SELECT 1 UNION ALL SELECT id + 1 FROM history WHERE id < 4096)
                INSERT INTO peer_outbox (key, id, envelope, submitted)
                SELECT 'legacy-' || id, 'legacy-' || id, x'00', 2 FROM history
                """)
            for envelope in pending {
                try db.execute(sql: "INSERT INTO peer_outbox (key, id, envelope) VALUES (?, ?, ?)",
                    arguments: [envelope.messageID.uuidString, envelope.messageID.uuidString, try envelope.encoded()])
            }
        }

        let transport = SyncTransport(); transport.active = true
        let merge = try h.merge(transport: transport)
        try await merge.flush()
        try await merge.flush()
        XCTAssertEqual(transport.sent, pending, "Only pending messages are submitted, once and in queue order")

        // Inspect the upgraded schema on a fresh SQLite connection.
        let upgraded = try DatabaseQueue(path: databasePath)
        let plans: [String] = try await upgraded.read { db in
            let queries = ["SELECT envelope, file FROM peer_outbox WHERE submitted = 0 ORDER BY rowid",
                "UPDATE peer_outbox SET submitted = 1 WHERE id = 'message'",
                "SELECT envelope, file FROM peer_outbox WHERE id = 'message'"]
            return try queries.map { query in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN " + query).map { $0["detail"] as String }.joined(separator: "\n")
            }
        }
        for plan in plans {
            XCTAssertTrue(plan.contains("SEARCH peer_outbox USING INDEX"), plan)
            XCTAssertFalse(plan.contains("USE TEMP B-TREE"), plan)
        }
    }

    func testMergingReceiptReadsOnlyItsNotesInboxAndAcceptsAnOlderWriter() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let databaseURL = h.root.appendingPathComponent("whim.sqlite")
        let inbox = try ConnectivityInbox(databaseURL: databaseURL)
        let unrelated = ConnectivityEnvelope(payload: .deletion(NoteID()))
        try inbox.capture(unrelated.encoded())
        let metadata = NoteTransfer(id: .init(), recordingSessionID: .init(), title: "Older writer",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let legacy = ConnectivityEnvelope(payload: .noteMetadata(metadata))
        let db = try DatabaseQueue(path: databaseURL.path)
        try await db.write { db in
            try db.execute(sql: "UPDATE peer_inbox SET envelope = ? WHERE id = ?",
                arguments: [Data("Invalid unrelated payload".utf8), unrelated.messageID.uuidString])
            try db.execute(sql: "INSERT INTO peer_inbox (id, envelope, is_reset) VALUES (?, ?, 0)",
                arguments: [legacy.messageID.uuidString, try legacy.encoded()])
        }

        let merge = try h.merge()
        let receipt = Receipt(attemptID: .init(), noteID: metadata.id, receivedAt: Date(), statusCode: 204)
        let merged = try await merge.apply(.init(payload: .receipt(receipt)))
        let note = try await h.store.note(id: metadata.id)
        XCTAssertEqual(merged, metadata.id)
        XCTAssertEqual(note?.delivery.receipt, receipt)
        do {
            try await merge.recoverPreparedState()
            XCTFail("Full replay must still validate unrelated payloads")
        } catch is DecodingError {}

        try await db.write { db in
            try db.execute(sql: "DELETE FROM peer_inbox WHERE id = ?", arguments: [unrelated.messageID.uuidString])
        }
        try await merge.recoverPreparedState()
        let classified = try await db.read { db in
            try String.fetchOne(db, sql: "SELECT note_id FROM peer_inbox WHERE id = ?", arguments: [legacy.messageID.uuidString])
        }
        XCTAssertEqual(classified, metadata.id.rawValue.uuidString)
    }

    func testCaptureResetCheckDoesNotDecodeAnOrdinaryInboxEntry() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let databaseURL = h.root.appendingPathComponent("whim.sqlite")
        let ordinary = ConnectivityEnvelope(payload: .acknowledgement(.durable(UUID())))
        try ConnectivityInbox(databaseURL: databaseURL).capture(ordinary.encoded())
        let db = try DatabaseQueue(path: databaseURL.path)
        try await db.write { db in
            try db.execute(sql: "UPDATE peer_inbox SET envelope = ? WHERE id = ?",
                arguments: [Data("Invalid ordinary payload".utf8), ordinary.messageID.uuidString])
        }

        let service = try h.merge()
        let resetRecovered = try await service.recoverReset()
        XCTAssertFalse(resetRecovered)
        do {
            try await service.recoverPreparedState()
            XCTFail("Ordinary replay must still validate its payloads")
        } catch is DecodingError {}
    }

    func testCaptureResetCheckRecoversNewestResetFromLegacyInbox() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let db = try DatabaseQueue(path: h.root.appendingPathComponent("whim.sqlite").path)
        let generations = [1, 3].map { ResetGeneration(counter: $0, origin: UUID()) }
        let envelopes = generations.map { ConnectivityEnvelope(generation: $0, payload: .reset) }
        let noteID = NoteID()
        _ = try await h.store.saveFinalized(.init(id: noteID, recordingSessionID: RecordingSessionID(),
            title: "Note before reset", titleSource: .timestamp, createdAt: Date(), duration: 2,
            source: .iphone, captureOutcome: .completed, requiresReview: false, audioURL: h.files.audioURL(for: noteID)))
        try await db.write { db in
            try db.execute(sql: "CREATE TABLE peer_inbox (id TEXT PRIMARY KEY, envelope BLOB NOT NULL)")
            for envelope in envelopes {
                try db.execute(sql: "INSERT INTO peer_inbox (id, envelope) VALUES (?, ?)",
                    arguments: [envelope.messageID.uuidString, try envelope.encoded()])
            }
        }

        let service = try h.merge()
        let resetRecovered = try await service.recoverReset()
        let generation = try await service.generation()
        let note = try await h.store.note(id: noteID)
        XCTAssertTrue(resetRecovered)
        XCTAssertEqual(generation, generations.last)
        XCTAssertNil(note)

        let later = ConnectivityEnvelope(generation: .init(counter: 4, origin: UUID()), payload: .reset)
        try await db.write { db in
            try db.execute(sql: "INSERT INTO peer_inbox (id, envelope) VALUES (?, ?)",
                arguments: [later.messageID.uuidString, try later.encoded()])
        }
        let laterRecovered = try await service.recoverReset()
        let laterGeneration = try await service.generation()
        XCTAssertTrue(laterRecovered)
        XCTAssertEqual(laterGeneration, later.generation)
    }

    func testDelegateInboxSurvivesProcessExitBeforeActorHandoffAndRedactsAttemptQuery() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Captured before return",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
        let inbox = try ConnectivityInbox(databaseURL: h.root.appendingPathComponent("whim.sqlite"))
        try inbox.capture(envelope.encoded())
        let attempt = Attempt(noteID: metadata.id, configurationRevisionID: ConfigurationRevisionID(), device: .appleWatch,
            endpoint: .init(scheme: "https", host: "example.com", path: "/receive?private-query"), startedAt: Date())
        try inbox.capture(ConnectivityEnvelope(payload: .attempt(.failed(.init(attempt: attempt,
            failedAt: Date(), reason: .network, responseExcerpt: "private-response")))).encoded())
        let restarted = try h.merge()
        try await restarted.recover()
        _ = try await restarted.receiveFile(at: h.fixture, metadata: envelope)
        let note = try await h.store.listNotes(filter: .all).first
        XCTAssertEqual(note?.id, metadata.id)
        for file in try FileManager.default.contentsOfDirectory(at: h.root, includingPropertiesForKeys: nil)
            where file.lastPathComponent.hasPrefix("whim.sqlite") {
            let bytes = try Data(contentsOf: file)
            XCTAssertNil(bytes.range(of: Data("private-query".utf8)))
            XCTAssertNil(bytes.range(of: Data("private-response".utf8)))
        }
        try inbox.capture(ConnectivityEnvelope(generation: .init(counter: 100, origin: UUID()), payload: .reset).encoded())
        try await h.merge().recover()
        let afterReset = try await h.store.listNotes(filter: .all)
        XCTAssertTrue(afterReset.isEmpty, "A reset captured before process exit is applied on receiver launch")
    }

    func testFailedPeerCaptureReplaysSameMessageUntilDurableAcknowledgementWithoutAckLoops() async throws {
        let source = try SyncHarness(); defer { source.remove() }
        let receiver = try SyncHarness(); defer { receiver.remove() }
        let sourceTransport = SyncTransport(); sourceTransport.active = true
        let receiverTransport = SyncTransport(); receiverTransport.active = true
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Replay",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
        let importer = try source.merge()
        _ = try await importer.apply(envelope)
        _ = try await importer.receiveFile(at: source.fixture, metadata: envelope)
        func sender() throws -> ConnectivityMergeService {
            try .init(store: source.store, files: source.files, databaseURL: source.root.appendingPathComponent("whim.sqlite"),
                root: source.root.appendingPathComponent("Peer"), device: .appleWatch, transport: sourceTransport)
        }
        let destination = try ConnectivityMergeService(store: receiver.store, files: receiver.files,
            databaseURL: receiver.root.appendingPathComponent("whim.sqlite"), root: receiver.root.appendingPathComponent("Peer"),
            device: .iphone, transport: receiverTransport)
        try await sender().queueNote(metadata.id)
        let fileEnvelope = try XCTUnwrap(sourceTransport.fileEnvelopes.first)
        do {
            _ = try await destination.receiveFile(at: receiver.root.appendingPathComponent("missing.m4a"), metadata: fileEnvelope)
            XCTFail("Missing OS file must not be acknowledged")
        } catch {}
        try await destination.flush()
        XCTAssertTrue(receiverTransport.sent.isEmpty)
        try await sender().activated()
        XCTAssertEqual(sourceTransport.fileEnvelopes.map(\.messageID), [fileEnvelope.messageID, fileEnvelope.messageID])
        _ = try await destination.receiveFile(at: source.fixture, metadata: fileEnvelope)
        try await destination.flush()
        let expected = ConnectivityEnvelope.Payload.acknowledgement(.durable(fileEnvelope.messageID))
        let acknowledgement = try XCTUnwrap(receiverTransport.sent.first { $0.payload == expected })
        _ = try await sender().apply(acknowledgement)
        _ = try await sender().apply(acknowledgement)
        try await sender().activated()
        XCTAssertEqual(sourceTransport.fileEnvelopes.count, 2)
        XCTAssertFalse(sourceTransport.sent.contains { $0.payload == .acknowledgement(.durable(acknowledgement.messageID)) })
    }

    func testPendingResetCannotStampAnOldNoteWithTheNewGeneration() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Old Note",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let importer = try h.merge()
        let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
        _ = try await importer.apply(envelope)
        _ = try await importer.receiveFile(at: h.fixture, metadata: envelope)
        let transport = SyncTransport(); transport.active = true
        let merge = try ConnectivityMergeService(store: h.store, files: h.files, databaseURL: h.root.appendingPathComponent("whim.sqlite"),
            root: h.root.appendingPathComponent("Peer"), device: .appleWatch, transport: transport)
        _ = try await merge.prepareReset()
        try await merge.queueNote(metadata.id)
        XCTAssertTrue(transport.files.isEmpty)
        XCTAssertFalse(transport.sent.contains { if case .noteMetadata = $0.payload { true } else { false } })
    }

    func testFinalizedWatchNoteQueuesDurableMetadataAndFileWithoutReachability() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Watch Note",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
        let importer = try h.merge()
        _ = try await importer.apply(envelope)
        _ = try await importer.receiveFile(at: h.fixture, metadata: envelope)
        let transport = SyncTransport()
        let sender = try ConnectivityMergeService(store: h.store, files: h.files,
            databaseURL: h.root.appendingPathComponent("whim.sqlite"), root: h.root.appendingPathComponent("Peer"),
            device: .appleWatch, transport: transport)
        try await sender.queueNote(metadata.id)
        XCTAssertTrue(transport.sent.isEmpty)
        transport.active = true
        let restarted = try ConnectivityMergeService(store: h.store, files: h.files,
            databaseURL: h.root.appendingPathComponent("whim.sqlite"), root: h.root.appendingPathComponent("Peer"),
            device: .appleWatch, transport: transport)
        try await restarted.flush()
        XCTAssertEqual(transport.files.count, 1)
        XCTAssertTrue(transport.sent.contains { if case .noteMetadata = $0.payload { true } else { false } })
        try await restarted.queueNote(metadata.id)
        try await restarted.flush()
        XCTAssertEqual(transport.files.count, 1, "Durably submitted duplicate snapshot is not requeued")
    }

    func testNewestConfigurationUsesKeychainAndNeverPersistsSecretEnvelope() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let keychain = SyncCredentials()
        let transport = SyncTransport(); transport.active = true
        let merge = try ConnectivityMergeService(store: h.store, files: h.files,
            databaseURL: h.root.appendingPathComponent("whim.sqlite"), root: h.root.appendingPathComponent("Peer"),
            device: .appleWatch, credentials: keychain, transport: transport)
        let old = ConfigurationRevision(id: ConfigurationRevisionID(), changedAt: Date(timeIntervalSince1970: 100),
            endpoint: .init(scheme: "https", host: "old.example.com", path: "/"))
        let newest = ConfigurationRevision(id: ConfigurationRevisionID(), changedAt: Date(timeIntervalSince1970: 200),
            endpoint: .init(scheme: "https", host: "new.example.com", path: "/"))
        let secrets = StoredWebhookCredentials(endpoint: URL(string: "https://new.example.com/?key=private-query")!,
            bearerToken: "private-bearer", hmacSecret: "private-hmac", customHeaders: [])
        try await merge.receiveConfiguration(.init(payload: .configuration(newest)), credentials: secrets)
        try await merge.receiveConfiguration(.init(payload: .configuration(old)), credentials: secrets)
        let revision = try await h.store.latestConfigurationRevision()
        XCTAssertEqual(revision, newest)
        let saved = await keychain.credentials(for: newest.id)
        XCTAssertEqual(saved, secrets)
        try await merge.flush()
        let expected = ConnectivityEnvelope.Payload.acknowledgement(.configuration(newest.id))
        XCTAssertTrue(transport.sent.map(\.payload).contains(expected))
        // Inspect bytes only for the security boundary, never as a projection assertion.
        for file in try FileManager.default.contentsOfDirectory(at: h.root, includingPropertiesForKeys: nil)
            where file.lastPathComponent.hasPrefix("whim.sqlite") {
            let bytes = try Data(contentsOf: file)
            for secret in ["private-query", "private-bearer", "private-hmac"] {
                XCTAssertNil(bytes.range(of: Data(secret.utf8)))
            }
        }
    }

    func testDeletionAndResetBarriersSurviveRestartAndRejectStaleData() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let old = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Before reset",
            titleSource: .timestamp, createdAt: Date(timeIntervalSince1970: 100), duration: 1,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false)
        let metadata = ConnectivityEnvelope(payload: .noteMetadata(old))
        let first = try h.merge()
        _ = try await first.apply(.init(payload: .deletion(old.id)))
        _ = try await first.receiveFile(at: h.fixture, metadata: metadata)
        _ = try await h.merge().apply(metadata)
        let deleted = try await h.store.listNotes(filter: .all)
        XCTAssertTrue(deleted.isEmpty)
        let tombstones = try await h.store.deletions()
        XCTAssertEqual(tombstones.first?.acknowledgedEndpoints, [.iphone])
        let reset = try await first.prepareReset(now: Date(timeIntervalSince1970: 200))
        _ = try await h.merge().apply(reset) // restart with a prepared, uncompleted reset
        _ = try await h.merge().apply(metadata)
        _ = try await h.merge().receiveFile(at: h.fixture, metadata: metadata)
        let stale = try await h.store.listNotes(filter: .all)
        XCTAssertTrue(stale.isEmpty)
        let current = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "After reset",
            titleSource: .timestamp, createdAt: Date(timeIntervalSince1970: 201), duration: 1,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false)
        let fresh = ConnectivityEnvelope(generation: reset.generation, payload: .noteMetadata(current))
        _ = try await h.merge().apply(fresh)
        _ = try await h.merge().receiveFile(at: h.fixture, metadata: fresh)
        _ = try await h.merge().apply(reset)
        let retained = try await h.store.listNotes(filter: .all)
        XCTAssertEqual(retained.map(\.id), [current.id], "A duplicate completed reset cannot erase new captures")
        let rollback = try await h.merge().prepareReset(now: Date(timeIntervalSince1970: 1))
        XCTAssertGreaterThan(rollback.generation, reset.generation)
    }

    func testUnknownHigherDataGenerationDoesNotAuthorizeErasure() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Future",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let message = ConnectivityEnvelope(generation: .init(counter: 9, origin: UUID()), payload: .noteMetadata(metadata))
        _ = try await h.merge().apply(message)
        _ = try await h.merge().receiveFile(at: h.fixture, metadata: message)
        let notes = try await h.store.listNotes(filter: .all)
        XCTAssertTrue(notes.isEmpty)
        let generation = try await h.merge().generation()
        XCTAssertEqual(generation, .initial)
        _ = try await h.merge().apply(.init(generation: message.generation, payload: .reset))
        let afterReset = try await h.store.listNotes(filter: .all)
        XCTAssertEqual(afterReset.map(\.id), [metadata.id], "Higher-generation file is deferred until its reset is authenticated")
    }

    func testFailuresReceiptsAndTitleConvergeAcrossAllMeaningfulOrders() async throws {
        let id = NoteID()
        let metadata = NoteTransfer(id: id, recordingSessionID: RecordingSessionID(), title: "Watch recording",
            titleSource: .timestamp, createdAt: Date(timeIntervalSince1970: 100), duration: 1,
            source: .appleWatch, captureOutcome: .completed, requiresReview: false)
        let watch = Attempt(noteID: id, configurationRevisionID: ConfigurationRevisionID(), device: .appleWatch,
            endpoint: .init(scheme: "https", host: "old.example.com", path: "/"), startedAt: Date(timeIntervalSince1970: 101))
        let phone = Attempt(noteID: id, configurationRevisionID: ConfigurationRevisionID(), device: .iphone,
            endpoint: .init(scheme: "https", host: "new.example.com", path: "/"), startedAt: Date(timeIntervalSince1970: 102))
        let early = Receipt(attemptID: watch.id, noteID: id, receivedAt: Date(timeIntervalSince1970: 103), statusCode: 201)
        let late = Receipt(attemptID: phone.id, noteID: id, receivedAt: Date(timeIntervalSince1970: 104), statusCode: 204)
        let messages: [ConnectivityEnvelope] = [
            .init(payload: .noteMetadata(metadata)),
            .init(payload: .attempt(.failed(.init(attempt: watch, failedAt: Date(timeIntervalSince1970: 105), reason: .network)))),
            .init(payload: .attempt(.failed(.init(attempt: phone, failedAt: Date(timeIntervalSince1970: 106), reason: .httpStatus(400))))),
            .init(payload: .receipt(late)), .init(payload: .receipt(early)),
            .init(payload: .title(.init(noteID: id, title: "An idea from the Watch", source: .transcription)))
        ]
        // Each event occurs before and after every other event, including duplicates and file handoff.
        for rotation in messages.indices {
            for reversed in [false, true] {
                let h = try SyncHarness(); defer { h.remove() }
                let merge = try h.merge()
                let order = Array(messages[rotation...] + messages[..<rotation])
                _ = try await merge.receiveFile(at: h.fixture, metadata: messages[0])
                for message in reversed ? order.reversed().map({ $0 }) : order {
                    _ = try await merge.apply(message)
                    _ = try await h.merge().apply(message)
                }
                let notes = try await h.store.listNotes(filter: .all)
                XCTAssertEqual(notes.first?.title, "An idea from the Watch")
                XCTAssertEqual(notes.first?.status, .sent)
                let note = try await h.store.note(id: id)
                XCTAssertEqual(note?.delivery.receipt, early, "Earliest success defines retention, independent of arrival")
                let attempts = try await h.store.deliveryAttempts(noteID: id)
                XCTAssertEqual(Set(attempts.map(\.id)), Set([watch.id, phone.id]))
            }
        }
    }

    func testFileAndMetadataImportInEitherOrderAcrossRestart() async throws {
        let noteID = NoteID()
        let metadata = NoteTransfer(id: noteID, recordingSessionID: RecordingSessionID(),
            title: "Watch recording", titleSource: .timestamp, createdAt: Date(timeIntervalSince1970: 100),
            duration: 1, source: .appleWatch, captureOutcome: .completed, requiresReview: false)
        var projections: [NoteProjection] = []
        for fileFirst in [false, true] {
            let harness = try SyncHarness()
            defer { harness.remove() }
            let first = try harness.merge()
            if fileFirst { _ = try await first.receiveFile(at: harness.fixture, metadata: .init(payload: .noteMetadata(metadata))) }
            else { _ = try await first.apply(.init(payload: .noteMetadata(metadata))) }
            let premature = try await harness.store.listNotes(filter: .all)
            XCTAssertTrue(premature.allSatisfy { !$0.hasLocalAudio }, "Metadata alone never claims playable local audio")
            let restarted = try harness.merge()
            if fileFirst { _ = try await restarted.apply(.init(payload: .noteMetadata(metadata))) }
            else { _ = try await restarted.receiveFile(at: harness.fixture, metadata: .init(payload: .noteMetadata(metadata))) }
            _ = try await restarted.apply(.init(payload: .noteMetadata(metadata)))
            let notes = try await harness.store.listNotes(filter: .all)
            XCTAssertEqual(notes.count, 1)
            projections += notes
            let note = try await harness.store.note(id: noteID)
            XCTAssertNil(harness.files.audioError(at: try XCTUnwrap(note).audioURL))
        }
        XCTAssertEqual(projections[0], projections[1])
    }

    func testInterruptedPendingCopyNeitherBlocksRecoveryNorSurvivesResend() async throws {
        for resendBeforeMetadata in [false, true] {
            let h = try SyncHarness(); defer { h.remove() }
            let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Watch recording",
                titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
                captureOutcome: .completed, requiresReview: false)
            let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
            _ = try await h.merge().receiveFile(at: h.fixture, metadata: envelope)
            try h.truncate(try h.pendingAudio(metadata.id))
            let restarted = try h.merge()
            if resendBeforeMetadata {
                _ = try await restarted.receiveFile(at: h.fixture, metadata: envelope)
                _ = try await restarted.apply(envelope)
            } else {
                _ = try await restarted.apply(envelope)
                try await restarted.recover()
                let notes = try await h.store.listNotes(filter: .all)
                XCTAssertEqual(notes.count, 1, "A truncated transfer remains visible without blocking recovery")
                XCTAssertFalse(try XCTUnwrap(notes.first).hasLocalAudio)
                _ = try await restarted.receiveFile(at: h.fixture, metadata: envelope)
            }
            let note = try await h.store.note(id: metadata.id)
            XCTAssertNil(h.files.audioError(at: try XCTUnwrap(note).audioURL))
            try await h.merge().recover()
        }
    }

    func testPeerAttemptOnRecoveredNoteFollowsReviewInsteadOfBlockingRecovery() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Interrupted on Watch",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .interrupted, requiresReview: true)
        let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
        let merge = try h.merge()
        _ = try await merge.receiveFile(at: h.fixture, metadata: envelope)
        _ = try await merge.apply(envelope)
        let imported = try await h.store.note(id: metadata.id)
        XCTAssertEqual(imported?.requiresReview, true)
        // The user taps Send on the Watch; only the Watch clears review, then reports its attempt.
        let attempt = Attempt(noteID: metadata.id, configurationRevisionID: ConfigurationRevisionID(), device: .appleWatch,
            endpoint: .init(scheme: "https", host: "example.com", path: "/receive"), startedAt: Date())
        let restarted = try h.merge()
        _ = try await restarted.apply(ConnectivityEnvelope(payload: .attempt(.started(attempt))))
        try await restarted.recover()
        try await h.merge().recover()
        let note = try await h.store.note(id: metadata.id)
        XCTAssertEqual(note?.requiresReview, false)
    }

    func testFailedOnlyPeerAttemptOnRecoveredNoteFollowsExplicitSendAcrossRecovery() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Recovered recording",
            titleSource: .recovered, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .recovered, requiresReview: true)
        let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
        let merge = try h.merge()
        _ = try await merge.receiveFile(at: h.fixture, metadata: envelope)
        _ = try await merge.apply(envelope)
        let imported = try await h.store.note(id: metadata.id)
        XCTAssertEqual(imported?.requiresReview, true)

        // Send clears review on Watch, but the Attempt fails before synchronization.
        // queueNote sends only the finished failure, without a separate started event.
        let attempt = Attempt(noteID: metadata.id, configurationRevisionID: ConfigurationRevisionID(), device: .appleWatch,
            endpoint: .init(scheme: "https", host: "example.com", path: "/receive"), startedAt: Date())
        let sentMetadata = NoteTransfer(id: metadata.id, recordingSessionID: metadata.recordingSessionID,
            title: metadata.title, titleSource: metadata.titleSource, createdAt: metadata.createdAt,
            duration: metadata.duration, source: metadata.source, captureOutcome: metadata.captureOutcome, requiresReview: false)
        let restarted = try h.merge()
        _ = try await restarted.apply(.init(payload: .noteMetadata(sentMetadata)))
        _ = try await restarted.apply(.init(payload: .attempt(.failed(.init(attempt: attempt, failedAt: Date(), reason: .network)))))
        try await restarted.recover()
        try await h.merge().recover()
        let note = try await h.store.note(id: metadata.id)
        XCTAssertEqual(note?.requiresReview, false)
        let attempts = try await h.store.deliveryAttempts(noteID: metadata.id)
        XCTAssertEqual(attempts.map(\.id), [attempt.id])
        XCTAssertEqual(note?.delivery.failedAttempts.first?.reason, .network)
    }

    func testRecoveredPeerNoteWithoutAttemptRemainsReviewRequiredAcrossRecovery() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Recovered recording",
            titleSource: .recovered, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .recovered, requiresReview: true)
        let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
        let merge = try h.merge()
        _ = try await merge.receiveFile(at: h.fixture, metadata: envelope)
        _ = try await merge.apply(envelope)
        try await merge.recover()
        try await h.merge().recover()
        let note = try await h.store.note(id: metadata.id)
        XCTAssertEqual(note?.requiresReview, true)
        XCTAssertEqual(note?.isDeliveryEligible, false)
    }

    func testPeerAttemptOnRecoveredNoteWithLocalAudioErrorDoesNotBlockRecovery() async throws {
        for failed in [false, true] {
            let h = try SyncHarness(); defer { h.remove() }
            let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Recovered recording",
                titleSource: .recovered, createdAt: Date(), duration: 1, source: .appleWatch,
                captureOutcome: .recovered, requiresReview: true)
            let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
            let merge = try h.merge()
            _ = try await merge.receiveFile(at: h.fixture, metadata: envelope)
            _ = try await merge.apply(envelope)
            try await h.store.recordLocalError(.unreadable, noteID: metadata.id)
            let attempt = Attempt(noteID: metadata.id, configurationRevisionID: ConfigurationRevisionID(), device: .appleWatch,
                endpoint: .init(scheme: "https", host: "example.com", path: "/receive"), startedAt: Date())
            let transfer: AttemptTransfer = failed
                ? .failed(.init(attempt: attempt, failedAt: Date(), reason: .network)) : .started(attempt)
            _ = try await merge.apply(.init(payload: .attempt(transfer)))
            try await merge.recover()
            try await h.merge().recover()
            let note = try await h.store.note(id: metadata.id)
            XCTAssertEqual(note?.requiresReview, true)
            XCTAssertEqual(note?.localError, .unreadable)
            XCTAssertEqual(note?.isDeliveryEligible, false)
        }
    }

    func testPeerAttemptMergePropagatesInvalidEventInsteadOfTreatingItAsIneligible() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let merge = try h.merge()
        let ids = [NoteID(), NoteID()]
        for id in ids {
            let metadata = NoteTransfer(id: id, recordingSessionID: RecordingSessionID(), title: "Watch recording",
                titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
                captureOutcome: .completed, requiresReview: false)
            let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
            _ = try await merge.receiveFile(at: h.fixture, metadata: envelope)
            _ = try await merge.apply(envelope)
        }
        let attempt = Attempt(noteID: ids[0], configurationRevisionID: ConfigurationRevisionID(), device: .appleWatch,
            endpoint: .init(scheme: "https", host: "example.com", path: "/receive"), startedAt: Date())
        _ = try await merge.apply(.init(payload: .attempt(.started(attempt))))
        let conflicting = Attempt(id: attempt.id, noteID: ids[1], configurationRevisionID: attempt.configurationRevisionID,
            device: attempt.device, endpoint: attempt.endpoint, startedAt: attempt.startedAt)
        do {
            _ = try await merge.apply(.init(payload: .attempt(.failed(.init(attempt: conflicting, failedAt: Date(), reason: .network)))))
            XCTFail("An Attempt ID belonging to another Note must be rejected")
        } catch WhimStoreError.invalidEvent { }
    }

    func testTruncatedNoteAudioFromInterruptedImportIsReplaced() async throws {
        let h = try SyncHarness(); defer { h.remove() }
        let metadata = NoteTransfer(id: NoteID(), recordingSessionID: RecordingSessionID(), title: "Watch recording",
            titleSource: .timestamp, createdAt: Date(), duration: 1, source: .appleWatch,
            captureOutcome: .completed, requiresReview: false)
        let envelope = ConnectivityEnvelope(payload: .noteMetadata(metadata))
        _ = try await h.merge().receiveFile(at: h.fixture, metadata: envelope)
        let audio = h.files.audioURL(for: metadata.id)
        try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: h.fixture, to: audio)
        try h.truncate(audio)
        let restarted = try h.merge()
        _ = try await restarted.apply(envelope)
        let note = try await h.store.note(id: metadata.id)
        XCTAssertNil(h.files.audioError(at: try XCTUnwrap(note).audioURL))
        try await restarted.recover()
    }
}

/// Scheduling fault injection only: every value and mutation comes from the real
/// SQLite store. Pause one already-read snapshot to model suspension of a process.
private actor PausingSynchronizationStore: WhimStore {
    let base: SQLiteWhimStore
    let paused: XCTestExpectation
    var reads = 0
    var released = false
    var continuation: CheckedContinuation<Void, Never>?
    init(base: SQLiteWhimStore, paused: XCTestExpectation) { self.base = base; self.paused = paused }
    func note(id: NoteID) async throws -> Note? {
        let snapshot = try await base.note(id: id)
        reads += 1
        if reads == 2 && !released {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                paused.fulfill()
            }
        }
        return snapshot
    }
    func resume() { released = true; continuation?.resume(); continuation = nil }
    func markAudioExpired(noteID: NoteID, at date: Date) async throws -> Bool { try await base.markAudioExpired(noteID: noteID, at: date) }
    func latestConfigurationRevision() async throws -> ConfigurationRevision? { try await base.latestConfigurationRevision() }
    func deliveryAttempts(noteID: NoteID) async throws -> [Attempt] { try await base.deliveryAttempts(noteID: noteID) }
    func beginRetryCycle(noteID: NoteID) async throws -> Bool { try await base.beginRetryCycle(noteID: noteID) }
    func markExhaustionNotified(noteID: NoteID, retryCycle: Int) async throws -> Bool { try await base.markExhaustionNotified(noteID: noteID, retryCycle: retryCycle) }
    func reset() async throws { try await base.reset() }
    func recordLocalError(_ error: LocalAudioError, noteID: NoteID) async throws { try await base.recordLocalError(error, noteID: noteID) }
    func saveRecoveryError(_ recording: FinalizedRecording, error: LocalAudioError) async throws { try await base.saveRecoveryError(recording, error: error) }
    func send(noteID: NoteID) async throws { try await base.send(noteID: noteID) }
    func saveRecordingSession(_ session: RecordingSession) async throws { try await base.saveRecordingSession(session) }
    func recordingSessions() async throws -> [RecordingSession] { try await base.recordingSessions() }
    func discardRecordingSession(sessionID: RecordingSessionID) async throws { try await base.discardRecordingSession(sessionID: sessionID) }
    func recordSessionError(_ error: LocalAudioError, sessionID: RecordingSessionID) async throws { try await base.recordSessionError(error, sessionID: sessionID) }
    func delete(noteID: NoteID) async throws { try await base.delete(noteID: noteID) }
    func acknowledgeDeletion(noteID: NoteID, endpoint: AttemptDevice) async throws { try await base.acknowledgeDeletion(noteID: noteID, endpoint: endpoint) }
    func deletions() async throws -> [DeletionTombstone] { try await base.deletions() }
    func saveConfigurationRevision(_ revision: ConfigurationRevision) async throws { try await base.saveConfigurationRevision(revision) }
    func configurationRevision(for noteID: NoteID) async throws -> ConfigurationRevision? { try await base.configurationRevision(for: noteID) }
    func listNotes(filter: NoteFilter) async throws -> [NoteProjection] { try await base.listNotes(filter: filter) }
    func saveFinalized(_ recording: FinalizedRecording) async throws -> Note { try await base.saveFinalized(recording) }
    func savePendingPeerNote(_ recording: FinalizedRecording) async throws -> Note { try await base.savePendingPeerNote(recording) }
    func setAudioSynchronization(_ value: AudioSynchronization?, noteID: NoteID) async throws { try await base.setAudioSynchronization(value, noteID: noteID) }
    func replaceAudioSynchronization(_ expected: AudioSynchronization, with value: AudioSynchronization, noteID: NoteID) async throws -> Bool {
        try await base.replaceAudioSynchronization(expected, with: value, noteID: noteID)
    }
    func updateTitle(noteID: NoteID, title: String, source: TitleSource) async throws { try await base.updateTitle(noteID: noteID, title: title, source: source) }
    func apply(_ event: DeliveryEvent, to noteID: NoteID) async throws -> Delivery { try await base.apply(event, to: noteID) }
    func acquireLease(_ kind: LeaseKind, noteID: NoteID, owner: UUID, until: Date) async throws -> Bool { try await base.acquireLease(kind, noteID: noteID, owner: owner, until: until) }
    func releaseLease(_ kind: LeaseKind, noteID: NoteID, owner: UUID) async throws { try await base.releaseLease(kind, noteID: noteID, owner: owner) }
}

private struct SyncHarness {
    let root: URL
    let store: SQLiteWhimStore
    let files: AudioFileStore
    var fixture: URL { Bundle.module.url(forResource: "configuration-test-fixture", withExtension: "m4a", subdirectory: "Fixtures")! }
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = try .open(at: root.appendingPathComponent("whim.sqlite"))
        files = try .init(root: root.appendingPathComponent("Audio"), closeWriter: { _ in })
    }
    func merge(transport: (any PeerTransport)? = nil, device: AttemptDevice = .iphone) throws -> ConnectivityMergeService {
        try .init(store: store, files: files, databaseURL: root.appendingPathComponent("whim.sqlite"), root: root.appendingPathComponent("Peer"), device: device, transport: transport)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func pendingAudio(_ id: NoteID) throws -> URL {
        let peer = root.appendingPathComponent("Peer")
        let generations = try FileManager.default.contentsOfDirectory(at: peer, includingPropertiesForKeys: nil)
        return try XCTUnwrap(generations.map { $0.appendingPathComponent(id.rawValue.uuidString + ".m4a") }
            .first { FileManager.default.fileExists(atPath: $0.path) })
    }
    /// Leaves what an interrupted copy leaves: the start of the file under the final name.
    func truncate(_ url: URL) throws {
        let data = try Data(contentsOf: url)
        try data.prefix(data.count / 3).write(to: url)
    }
}

private actor SyncCredentials: CredentialStore {
    var values: [ConfigurationRevisionID: StoredWebhookCredentials] = [:]
    private(set) var readCount = 0
    private var suspendedRead: (id: ConfigurationRevisionID, entered: XCTestExpectation, gate: AsyncStream<Void>)?
    func save(_ value: StoredWebhookCredentials, for id: ConfigurationRevisionID) { values[id] = value }
    func credentials(for id: ConfigurationRevisionID) async -> StoredWebhookCredentials? {
        readCount += 1
        if let suspendedRead, suspendedRead.id == id {
            self.suspendedRead = nil
            suspendedRead.entered.fulfill()
            for await _ in suspendedRead.gate {}
        }
        return values[id]
    }
    func suspendRead(of id: ConfigurationRevisionID, entered: XCTestExpectation, gate: AsyncStream<Void>) {
        suspendedRead = (id, entered, gate)
    }
    func remove(for id: ConfigurationRevisionID) { values[id] = nil }
    func removeAll() { values = [:] }
}

private final class SyncTransport: PeerTransport, @unchecked Sendable {
    var active = false
    var available = true
    var contexts: [ConnectivityEnvelope] = []
    var sent: [ConnectivityEnvelope] = []
    var files: [URL] = []
    var fileEnvelopes: [ConnectivityEnvelope] = []
    var audioRequests: [AudioTransferRequest] {
        sent.compactMap { if case .audioRequest(let value) = $0.payload { value } else { nil } }
    }
    var isAvailable: Bool { available }
    var isActivated: Bool { active }
    func activate(receive: @escaping @Sendable (PeerEvent) -> Void) {}
    var batches = 0
    var transfersBeforeFailure: Int?
    func withTransferBatch(_ body: () throws -> Void) rethrows { batches += 1; try body() }
    func transfer(_ envelope: ConnectivityEnvelope) throws {
        if let remaining = transfersBeforeFailure {
            guard remaining > 0 else { throw ConnectivityError.inactiveSession }
            transfersBeforeFailure = remaining - 1
        }
        sent.append(envelope)
    }
    func transferFile(at url: URL, metadata: ConnectivityEnvelope) throws { files.append(url); fileEnvelopes.append(metadata) }
    func updateContext(_ envelope: ConnectivityEnvelope, credentials: StoredWebhookCredentials?) throws {
        guard available else { throw NSError(domain: "WCErrorDomain", code: 7006) }
        contexts.append(envelope)
    }
}

/// The filesystem durability boundary fails; owned validation, merge and SQLite remain real.
private struct FailingSyncDurabilityFiles: AudioFileManaging {
    let base: AudioFileStore
    func durableAudio(noteID: NoteID) throws -> FinalizedAudio? {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(POSIXErrorCode.ENOSPC.rawValue),
            userInfo: [NSLocalizedDescriptionKey: "/private/audio.m4a token=secret"])
    }
    func audioError(at url: URL) -> LocalAudioError? { base.audioError(at: url) }
    func claimOwnership(noteID: NoteID) throws -> AudioFileOwnership? { try base.claimOwnership(noteID: noteID) }
    func deleteTemporary(sessionID: RecordingSessionID) throws { try base.deleteTemporary(sessionID: sessionID) }
    func durableNoteIDs() throws -> [NoteID] { try base.durableNoteIDs() }
    func audioURL(for noteID: NoteID) -> URL { base.audioURL(for: noteID) }
    func temporaryURL(for sessionID: RecordingSessionID) throws -> URL { try base.temporaryURL(for: sessionID) }
    func finalize(sessionID: RecordingSessionID, noteID: NoteID) throws -> FinalizedAudio { try base.finalize(sessionID: sessionID, noteID: noteID) }
    func makeDeliveredProtectionStrict(noteID: NoteID) throws { try base.makeDeliveredProtectionStrict(noteID: noteID) }
    func delete(noteID: NoteID) throws { try base.delete(noteID: noteID) }
    func playablePartial(sessionID: RecordingSessionID) throws -> PartialAudio? { try base.playablePartial(sessionID: sessionID) }
}

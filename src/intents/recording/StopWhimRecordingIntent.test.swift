import AppIntents
import WhimCore
import XCTest

@MainActor final class StopWhimRecordingIntentTests: XCTestCase {
    func testStopFromSeparateIntentFinalizesTheAppsRecordingOnce() async throws {
        let fixture = try WhimFacadeHarness()
        defer { fixture.remove() }
        let permissions = MutablePermissions()
        await permissions.grant()
        let client = fixture.makeService(permissions: permissions)
        let runtime = WhimRuntime(make: { client })
        _ = try await client.startRecording(source: .iphone)
        _ = try await StopWhimRecordingIntent(runtime: runtime).perform()
        _ = try await StopWhimRecordingIntent(runtime: runtime).perform()
        let notes = try await client.listNotes(filter: .all)
        let active = try await client.activeRecording()
        XCTAssertEqual(notes.count, 1)
        XCTAssertNil(active)
    }

    // Break: the intent returns during the end sound. Its Live Activity is gone by then, so iOS ends the app.
    func testEveryStoppingIntentOutlastsTheAudioSession() async throws {
        for (kind, fails) in [("activity", false), ("stop", false), ("toggle", false), ("activity", true)] {
            let fixture = try WhimFacadeHarness()
            defer { fixture.remove() }
            let permissions = MutablePermissions()
            await permissions.grant()
            let client = fixture.makeService(permissions: permissions)
            let runtime = WhimRuntime(make: { client })
            let recording = try await client.startRecording(source: .iphone)
            await fixture.recorder.playEndSound()
            if fails { await fixture.recorder.failStop() }
            do {
                switch kind {
                case "activity":
                    _ = try await StopWhimRecordingActivityIntent(
                        sessionID: recording.sessionID, runtime: runtime).perform()
                case "stop": _ = try await StopWhimRecordingIntent(runtime: runtime).perform()
                default: _ = try await RecordWhimIntent(runtime: runtime).perform()
                }
                XCTAssertFalse(fails, kind)
            } catch { XCTAssertTrue(fails, "\(kind): \(error)") }
            let usesSession = await fixture.recorder.usesSession, active = try await client.activeRecording()
            XCTAssertFalse(usesSession, "\(kind), fails: \(fails)")
            XCTAssertNil(active)
        }
    }
}

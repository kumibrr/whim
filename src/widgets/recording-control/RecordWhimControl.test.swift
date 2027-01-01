import XCTest

#if os(watchOS)
import SwiftUI
import UIKit

@MainActor final class RecordWhimControlTests: XCTestCase {
    func testWatchControlShowsTheCompactWhimMarkSymbol() throws {
        XCTAssertEqual(RecordWhimControlLabel.symbolName, "whim.small.symbol")
        let image = try XCTUnwrap(UIImage(named: RecordWhimControlLabel.symbolName))
        XCTAssertTrue(image.isSymbolImage, "The Watch app must bundle the compact Whim mark as a custom symbol")
    }

    // The system picker renders the icon outside the extension that owns its assets.
    func testWatchControlIconRendersOutsideTheWidgetExtension() throws {
        guard #available(watchOS 26, *) else { throw XCTSkip("Watch controls require watchOS 26") }
        let renderer = ImageRenderer(content: RecordWhimControlLabel.content
            .labelStyle(.iconOnly)
            .foregroundStyle(.white)
            .frame(width: 48, height: 32))
        let image = try XCTUnwrap(renderer.cgImage)
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        XCTAssertTrue(data.contains { $0 > 100 }, "The control should contain a visible glyph")
    }
}
#else
import AppIntents
import UIKit
import WhimCore

@MainActor final class RecordWhimControlTests: XCTestCase {
    // Break: the Lock Screen control asks for Face ID or shows the app before it records.
    func testControlRecordsInTheBackgroundWithoutAuthentication() {
        let action = type(of: RecordWhimControl().action)
        XCTAssertFalse(action.openAppWhenRun)
        XCTAssertEqual(action.authenticationPolicy, .alwaysAllowed)
        XCTAssertTrue((action as Any) is any AudioRecordingIntent.Type, "iOS lets only a recording intent use the microphone in the background")
        XCTAssertTrue((action as Any) is any LiveActivityIntent.Type, "The widget extension must not perform the intent")
        if #available(iOS 26, *) {
            XCTAssertEqual(action.supportedModes, [.background, .foreground(.dynamic)])
        }
    }

    // Break: the Lock Screen control does not share the shortcut's stop-and-send behavior.
    func testControlStartsThenStopsAndSaves() async throws {
        let fixture = try WhimFacadeHarness()
        defer { fixture.remove() }
        let permissions = MutablePermissions()
        await permissions.grant()
        let client = fixture.makeService(permissions: permissions)
        let runtime = WhimRuntime(make: { client })
        let control = RecordWhimControl(action: RecordWhimIntent(runtime: runtime))
        _ = try await control.action.perform()
        let first = try await client.activeRecording()
        _ = try await control.action.perform()
        let second = try await client.activeRecording()
        XCTAssertNotNil(first)
        XCTAssertNil(second)
        let notes = try await client.listNotes(filter: .all)
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes.first?.status, .setupRequired)
    }

    // Break: the control ends the app, because its intent uses a dependency that iOS never set.
    // iOS creates the intent without arguments, so this uses the app's own services. Without
    // microphone access the intent asks to continue in the app. With it, it records and stops.
    func testControlWorksTheWayTheSystemCreatesIt() async throws {
        // An unset dependency falls back to the last one set in this process, which would hide the break.
        let leftover = LeftoverRuntime()
        let earlier = RecordWhimIntent(runtime: WhimRuntime(make: { try await leftover.use() }))
        defer { withExtendedLifetime(earlier) {} }
        let client = try await WhimRuntime.shared.service()
        let known = Set(try await client.listNotes(filter: .all).map(\.id))
        let mayRecord = try await client.settings().permissions.microphone == .granted
        do {
            _ = try await RecordWhimControl().action.perform()
            let started = try await client.activeRecording()
            XCTAssertNotNil(started)
            _ = try await RecordWhimControl().action.perform()
            let stopped = try await client.activeRecording()
            XCTAssertNil(stopped)
        } catch { XCTAssertFalse(mayRecord, "\(error)") }
        let usedLeftover = await leftover.used
        XCTAssertFalse(usedLeftover, "The control must use the app's own services")
        for note in try await client.listNotes(filter: .all) where !known.contains(note.id) {
            try await client.delete(noteID: note.id)
        }
    }

    // Break: the control shows a glyph other than the compact Whim mark, or one Control Center cannot render.
    func testControlShowsTheCompactWhimMarkSymbol() throws {
        XCTAssertEqual(RecordWhimControlLabel.symbolName, "whim.small.symbol")
        let image = try XCTUnwrap(UIImage(named: RecordWhimControlLabel.symbolName, in: Bundle(for: Self.self), with: nil))
        XCTAssertTrue(image.isSymbolImage, "Controls only render symbols, so the compact mark must ship as a custom symbol")
    }
}

private actor LeftoverRuntime {
    private(set) var used = false
    func use() throws -> WhimService { used = true; throw CancellationError() }
}
#endif

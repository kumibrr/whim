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
    func testControlRequiresTheIPhoneAppAndLocalAuthentication() {
        let action = type(of: RecordWhimControl().action)
        XCTAssertTrue(action.openAppWhenRun)
        XCTAssertEqual(action.authenticationPolicy, .requiresLocalDeviceAuthentication)
        if #available(iOS 26, *) {
            XCTAssertEqual(action.supportedModes, .foreground(.immediate))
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
        let control = RecordWhimControl(action: OpenIPhoneRecorderIntent(runtime: runtime))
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

    // Break: the control shows a glyph other than the compact Whim mark, or one Control Center cannot render.
    func testControlShowsTheCompactWhimMarkSymbol() throws {
        XCTAssertEqual(RecordWhimControlLabel.symbolName, "whim.small.symbol")
        let image = try XCTUnwrap(UIImage(named: RecordWhimControlLabel.symbolName, in: Bundle(for: Self.self), with: nil))
        XCTAssertTrue(image.isSymbolImage, "Controls only render symbols, so the compact mark must ship as a custom symbol")
    }
}
#endif

import XCTest
@testable import WhimCore

final class WatchAudioSessionAdapterTests: XCTestCase {
    func testCaptureConfiguresBeforeActivationAndReleasesSession() throws {
        let hardware = WatchSessionHardware()
        let adapter = WatchAudioSessionAdapter(
            configure: { hardware.values.append("record/default") },
            setActive: { active in hardware.values.append(active ? "active" : "inactive") },
            startExtendedRuntime: { hardware.values.append("extended:start") },
            stopExtendedRuntime: { hardware.values.append("extended:stop") }
        )
        try adapter.activate()
        adapter.deactivate()
        XCTAssertEqual(
            hardware.values,
            ["record/default", "active", "extended:start", "extended:stop", "inactive"]
        )
    }

    func testFailedActivationDoesNotStartExtendedRuntimeSession() {
        enum SampleError: Error { case failed }
        let hardware = WatchSessionHardware()
        let adapter = WatchAudioSessionAdapter(
            configure: { hardware.values.append("record/default") },
            setActive: { _ in throw SampleError.failed },
            startExtendedRuntime: { hardware.values.append("extended:start") },
            stopExtendedRuntime: { hardware.values.append("extended:stop") }
        )
        XCTAssertThrowsError(try adapter.activate())
        XCTAssertEqual(hardware.values, ["record/default"])
    }
}
private final class WatchSessionHardware: @unchecked Sendable { var values: [String] = [] }

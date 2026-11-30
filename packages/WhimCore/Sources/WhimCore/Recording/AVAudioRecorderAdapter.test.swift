import Foundation
import XCTest
@testable import WhimCore

final class AVAudioRecorderAdapterTests: XCTestCase {
    // Break: start checks newly created hardware instead of the adapter's active recorder.
    func testSecondStartRejectsWithoutReplacingTheActiveHardware() async throws {
        let active = AudioRecorderHardwareFake(elapsed: 1, peakPowerDBFS: -12)
        let replacement = AudioRecorderHardwareFake(elapsed: 0, peakPowerDBFS: -160)
        let factory = AudioRecorderHardwareFactoryFake([active, replacement])
        let adapter = AVAudioRecorderAdapter(makeHardware: { _ in factory.make() })
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/active.m4a"))
        defer { active.stop() }

        do {
            try await adapter.start(at: URL(fileURLWithPath: "/tmp/replacement.m4a"))
            XCTFail("An active recorder must reject a second start")
        } catch AVAudioRecorderAdapterError.couldNotStart { }

        XCTAssertTrue(active.isRecording)
        XCTAssertFalse(replacement.isRecording)
        await adapter.discard()
    }

    // Break: Stop cancels metering before sampling sound captured after the last timer tick.
    func testStopSamplesFinalPeakBeforeClosingEncoder() async throws {
        let hardware = AudioRecorderHardwareFake(elapsed: 0.05, peakPowerDBFS: -12)
        let adapter = AVAudioRecorderAdapter(makeHardware: { _ in hardware })
        let events = await adapter.events()
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/final-sample.m4a"))

        try await adapter.stop()

        let updateMeterCount = hardware.updateMeterCount
        XCTAssertEqual(updateMeterCount, 1)
        guard updateMeterCount == 1 else { return }
        var iterator = events.makeAsyncIterator()
        var received: [RecordingEvent] = []
        while let event = await iterator.next() {
            received.append(event)
            if case .encoderCompleted = event { break }
        }
        XCTAssertEqual(received, [
            .meter(elapsed: 0.05, peakPowerDBFS: -12),
            .elapsed(0.05),
            .peakPower(-12),
            .encoderCompleted(duration: 0.05, peakPowerDBFS: -12),
        ])
    }

    // Break: A delayed delegate callback from a discarded recorder clears a newer capture.
    func testDiscardedHardwareCompletionCannotCorruptNewCapture() async throws {
        let oldHardware = AudioRecorderHardwareFake(
            elapsed: 1,
            peakPowerDBFS: -20,
            completesWhenStopped: false
        )
        let newHardware = AudioRecorderHardwareFake(elapsed: 2, peakPowerDBFS: -8)
        let factory = AudioRecorderHardwareFactoryFake([oldHardware, newHardware])
        let adapter = AVAudioRecorderAdapter(makeHardware: { _ in factory.make() })
        let events = await adapter.events()

        try await adapter.start(at: URL(fileURLWithPath: "/tmp/old.m4a"))
        await adapter.discard()
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/new.m4a"))

        oldHardware.finish(successfully: true)
        try await adapter.stop()

        var iterator = events.makeAsyncIterator()
        var received: [RecordingEvent] = []
        while let event = await iterator.next() {
            received.append(event)
            if case .encoderCompleted = event { break }
        }
        XCTAssertEqual(received, [
            .meter(elapsed: 2, peakPowerDBFS: -8),
            .elapsed(2),
            .peakPower(-8),
            .encoderCompleted(duration: 2, peakPowerDBFS: -8),
        ])
    }

    // Break: A CoreAudio currentTime spike triggers an immediate 5-minute auto-stop,
    // or AVAudioRecorder.currentTime dropping to 0 after stop discards the captured duration.
    func testRecorderElapsedClockRejectsSpikesAndPreservesFinalDuration() {
        var clock = RecorderElapsedClock()
        clock.begin(at: 100.0)

        XCTAssertEqual(clock.elapsed(reported: 0.15, now: 100.2, isRecording: true), 0.15, accuracy: 0.001)
        // Corrupt CoreAudio jump past 5 minutes at 0.3s wall time must fall back to monotonic wall time.
        XCTAssertEqual(clock.elapsed(reported: 500.0, now: 100.3, isRecording: true), 0.3, accuracy: 0.001)
        // Non-finite or negative values must fall back to monotonic wall time.
        XCTAssertEqual(clock.elapsed(reported: .nan, now: 100.4, isRecording: true), 0.4, accuracy: 0.001)
        XCTAssertEqual(clock.elapsed(reported: -2.0, now: 100.5, isRecording: true), 0.5, accuracy: 0.001)
        // Stalled zero currentTime past wall-clock tolerance must fall back to wall time.
        XCTAssertEqual(clock.elapsed(reported: 0.0, now: 102.0, isRecording: true), 2.0, accuracy: 0.001)
        // Once stopped, AVAudioRecorder.currentTime drops to 0; freeze preserves the recorded duration.
        let frozen = clock.freeze(reported: 0.0, now: 102.5, isRecording: false)
        XCTAssertEqual(frozen, 2.5, accuracy: 0.001)
        XCTAssertEqual(clock.elapsed(reported: 0.0, now: 110.0, isRecording: false), 2.5, accuracy: 0.001)
    }

    // Break: Deactivating the audio session synchronously on the main thread during
    // audioRecorderDidFinishRecording causes an AVAudioSession hang risk.
    func testMainThreadFinishDeactivatesAudioSessionOffMainThread() async throws {
        let hardware = AudioRecorderHardwareFake(elapsed: 1.5, peakPowerDBFS: -12, completesWhenStopped: false)
        let deactivated = expectation(description: "audio session deactivated off main thread")
        let probe = MainThreadDeactivationProbe()
        let adapter = AVAudioRecorderAdapter(
            makeHardware: { _ in hardware },
            deactivateSession: {
                probe.record(Thread.isMainThread)
                deactivated.fulfill()
            }
        )
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/main-thread-finish.m4a"))

        await MainActor.run {
            hardware.finish(successfully: true)
        }

        await fulfillment(of: [deactivated], timeout: 2.0)
        XCTAssertEqual(probe.ranOnMainThread, false)
    }
}

private final class MainThreadDeactivationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    var ranOnMainThread: Bool? { lock.withLock { value } }
    func record(_ isMain: Bool) { lock.withLock { value = isMain } }
}

private final class AudioRecorderHardwareFake: AudioRecorderHardware, @unchecked Sendable {
    let elapsedTime: TimeInterval
    let peakPowerDBFS: Float
    var isRecording = false
    private(set) var updateMeterCount = 0
    private var eventHandler: (@Sendable (AudioRecorderHardwareEvent) -> Void)?
    private let completesWhenStopped: Bool

    init(elapsed: TimeInterval, peakPowerDBFS: Float, completesWhenStopped: Bool = true) {
        elapsedTime = elapsed
        self.peakPowerDBFS = peakPowerDBFS
        self.completesWhenStopped = completesWhenStopped
    }

    func setEventHandler(_ handler: @escaping @Sendable (AudioRecorderHardwareEvent) -> Void) {
        eventHandler = handler
    }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { isRecording = true; return true }
    func updateMeters() { updateMeterCount += 1 }
    func stop() {
        isRecording = false
        if completesWhenStopped { finish(successfully: true) }
    }
    func deleteRecording() -> Bool { true }
    func finish(successfully: Bool) { eventHandler?(.finished(successfully: successfully)) }
}

private final class AudioRecorderHardwareFactoryFake: @unchecked Sendable {
    private let lock = NSLock()
    private var hardware: [AudioRecorderHardwareFake]

    init(_ hardware: [AudioRecorderHardwareFake]) { self.hardware = hardware }

    func make() -> AudioRecorderHardwareFake {
        lock.withLock { hardware.removeFirst() }
    }
}

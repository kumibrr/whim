import AVFoundation
import XCTest
@testable import WhimCore

final class RecordingNoiseTests: XCTestCase {
    // Break: the noise plays although nothing is being recorded.
    func testPlaysOnlyWhileAudioIsWritten() async throws {
        let output = NoiseOutputFake(), noise = RecordingNoise(stallTimeout: 0.3, output: output, isEnabled: { true })
        noise.begin()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(output.isPlaying, "Nothing was written yet")
        try await write(noise)
        XCTAssertTrue(output.isPlaying)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(output.isPlaying, "The microphone delivers nothing")
        try await write(noise)
        XCTAssertTrue(output.isPlaying, "The microphone is back")
        noise.stopAndWait()
        XCTAssertFalse(output.isPlaying)
        try await write(noise)
        XCTAssertFalse(output.isPlaying, "The recording has ended")
    }

    // Break: the noise comes out of the iPhone when the headset is removed.
    func testFollowsTheHeadset() async throws {
        let output = NoiseOutputFake(), noise = RecordingNoise(stallTimeout: 30, output: output, isEnabled: { true })
        output.reachesHeadset = false
        noise.begin()
        noise.wrote()
        // The next check by the timer is seconds away, so these changes come from the route alone.
        for headset in [true, false, true] {
            output.reachesHeadset = headset
            noise.routeChanged()
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(output.isPlaying, headset)
        }
        noise.stopAndWait()
    }

    func testOffMeansSilence() async throws {
        let output = NoiseOutputFake(), noise = RecordingNoise(stallTimeout: 0.3, output: output, isEnabled: { false })
        noise.begin()
        try await write(noise)
        XCTAssertFalse(noise.isActive)
        XCTAssertFalse(output.isPlaying)
    }

    // Break: a setting changed during capture switches the audio session under a running microphone.
    func testSettingIsReadOncePerRecording() {
        let setting = NoiseOutputFake() // Only a thread-safe flag here.
        setting.reachesHeadset = true
        let noise = RecordingNoise(output: NoiseOutputFake(), isEnabled: { setting.reachesHeadset })
        noise.begin()
        setting.reachesHeadset = false
        XCTAssertTrue(noise.isActive)
        noise.stopAndWait()
        noise.begin()
        XCTAssertFalse(noise.isActive)
    }

    // Break: the noise covers the end sound, or keeps the audio session busy when it is released.
    func testNoiseStopsBeforeTheEndSoundAndTheRelease() async throws {
        for ending in ["stop", "discard", "broken"] {
            let log = NoiseLog(), output = NoiseOutputFake(log: log)
            let noise = RecordingNoise(stallTimeout: 0.3, output: output, isEnabled: { true })
            let hardware = NoiseHardwareFake()
            let released = expectation(description: "session released")
            let adapter = AVAudioRecorderAdapter(makeHardware: { _ in hardware },
                deactivateSession: { log.add("release"); released.fulfill() }, endSound: NoiseEndSoundFake(log: log), noise: noise)
            try await adapter.start(at: URL(fileURLWithPath: "/tmp/noise.m4a"))
            XCTAssertTrue(noise.isActive)
            try await write(noise)
            log.clear()
            if ending == "stop" { try await adapter.stop() }
            if ending == "broken" { hardware.breakDown() }
            if ending != "stop" { await adapter.discard() }
            await fulfillment(of: [released], timeout: 2)
            XCTAssertEqual(log.values, ending == "discard" ? ["noise off", "release"] : ["noise off", "end sound", "release"], ending)
        }
    }

    // Break: a phone call ends capture while the noise keeps claiming that it runs.
    func testInterruptionStopsTheNoise() async throws {
        let output = NoiseOutputFake(), noise = RecordingNoise(stallTimeout: 30, output: output, isEnabled: { true })
        let hardware = NoiseHardwareFake()
        let adapter = AVAudioRecorderAdapter(makeHardware: { _ in hardware }, deactivateSession: {}, noise: noise)
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/noise.m4a"))
        noise.wrote()
        noise.routeChanged()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(output.isPlaying)
        hardware.interrupt()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(output.isPlaying)
        await adapter.discard()
    }

    // Break: the loop clicks at its seam, or is loud enough to disturb or to end up in the recording.
    func testNoiseIsQuietAndLoopsWithoutASeam() throws {
        let samples = NoiseTone.samples().map { Double($0) / Double(Int16.max) }
        XCTAssertLessThan(samples.map(abs).max() ?? 1, 0.13)
        let level = (samples.reduce(0) { $0 + $1 * $1 } / Double(samples.count)).squareRoot()
        XCTAssertEqual(level, 0.02, accuracy: 0.002)
        let steps = zip(samples, samples.dropFirst()).map { abs($1 - $0) }
        XCTAssertLessThanOrEqual(abs(samples[0] - samples[samples.count - 1]), steps.max() ?? 0)
        // No audible swell where the end fades into the start.
        let second = NoiseTone.sampleRate / 4
        for start in stride(from: 0, to: samples.count - second, by: second) {
            let part = samples[start..<start + second]
            XCTAssertEqual((part.reduce(0) { $0 + $1 * $1 } / Double(second)).squareRoot(), 0.02, accuracy: 0.008)
        }
        XCTAssertNoThrow(try AVAudioPlayer(data: WaveFile.data(NoiseTone.samples(), sampleRate: NoiseTone.sampleRate)))
    }

    private func write(_ noise: RecordingNoise) async throws {
        for _ in 0..<15 { noise.wrote(); try await Task.sleep(for: .milliseconds(20)) }
    }
}

private final class NoiseLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var values: [String] { lock.withLock { entries } }
    func add(_ value: String) { lock.withLock { entries.append(value) } }
    func clear() { lock.withLock { entries = [] } }
}

private final class NoiseOutputFake: NoiseOutput, @unchecked Sendable {
    private let lock = NSLock(), log: NoiseLog?
    private var headset = true, playing = false
    init(log: NoiseLog? = nil) { self.log = log }
    var reachesHeadset: Bool {
        get { lock.withLock { headset } }
        set { lock.withLock { headset = newValue } }
    }
    var isPlaying: Bool { lock.withLock { playing } }
    func play() { lock.withLock { playing = true } }
    func silence() { lock.withLock { playing = false }; log?.add("noise off") }
}

private final class NoiseEndSoundFake: EndSound {
    private let log: NoiseLog
    init(log: NoiseLog) { self.log = log }
    var isActive: Bool { true }
    func prepare() {}
    func load() {}
    func begin(capturing: Bool) -> TimeInterval? { log.add("end sound"); return 0.02 }
    func stop() {}
}

private final class NoiseHardwareFake: AudioRecorderHardware, @unchecked Sendable {
    private var handler: (@Sendable (AudioRecorderHardwareEvent) -> Void)?
    private(set) var isRecording = false
    let elapsedTime: TimeInterval = 2
    let peakPowerDBFS: Float = -12
    func setEventHandler(_ handler: @escaping @Sendable (AudioRecorderHardwareEvent) -> Void) { self.handler = handler }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { isRecording = true; return true }
    func updateMeters() {}
    func stop() { isRecording = false; handler?(.finished(successfully: true)) }
    func deleteRecording() -> Bool { true }
    func breakDown() { handler?(.failed) }
    func interrupt() { handler?(.interrupted) }
}

import AVFoundation
import XCTest
@testable import WhimCore

final class EndSoundTests: XCTestCase {
    // Break: the generated sound is not playable audio, or is silent.
    func testToneIsShortPlayableAudio() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try EndSoundTone.wave().write(to: url)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(Double(file.length) / file.fileFormat.sampleRate, EndSoundTone.duration, accuracy: 0.01)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = UnsafeBufferPointer(start: try XCTUnwrap(buffer.floatChannelData)[0], count: Int(buffer.frameLength))
        let peak = samples.map(abs).max() ?? 0
        XCTAssertGreaterThan(peak, 0.3)
        XCTAssertLessThan(peak, 0.5)
    }

    #if os(iOS)
    // Break: the sound comes out of the iPhone itself.
    func testOnlyHeadsetsPlayTheSound() {
        for port: AVAudioSession.Port in [.headphones, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .usbAudio] {
            XCTAssertTrue(HeadsetEndSound.isHeadset(port), port.rawValue)
        }
        for port: AVAudioSession.Port in [.builtInSpeaker, .builtInReceiver] {
            XCTAssertFalse(HeadsetEndSound.isHeadset(port), port.rawValue)
        }
    }
    #endif

    // Break: the session is released before or during the sound, or the Note waits for the sound.
    func testSoundPlaysAfterCaptureAndBeforeTheSessionIsReleased() async throws {
        let log = EventLog(), hardware = EndSoundHardwareFake(log: log)
        let released = expectation(description: "session released")
        let adapter = AVAudioRecorderAdapter(makeHardware: { _ in hardware },
            deactivateSession: { log.add("release"); released.fulfill() }, endSound: EndSoundFake(log: log))
        let events = await adapter.events()
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/end-sound.m4a"))
        log.clear()
        try await adapter.stop()
        for await event in events { if case .encoderCompleted = event { break } }
        await fulfillment(of: [released], timeout: 2)
        XCTAssertEqual(log.values, ["close", "sound", "silence", "release"])
    }

    // Break: a capture started during the sound loses its audio session.
    func testNewCaptureCutsTheSoundShortAndKeepsTheSession() async throws {
        let log = EventLog()
        let adapter = AVAudioRecorderAdapter(makeHardware: { _ in EndSoundHardwareFake(log: log) },
            deactivateSession: { log.add("release") }, endSound: EndSoundFake(log: log, duration: 0.2))
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/first.m4a"))
        log.clear()
        try await adapter.stop()
        while !log.values.contains("sound") { try await Task.sleep(for: .milliseconds(5)) }
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/second.m4a"))
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(log.values, ["close", "sound", "silence"])
        await adapter.discard()
    }

    // Break: discarding sounds like saving.
    func testDiscardIsSilent() async throws {
        let log = EventLog()
        let adapter = AVAudioRecorderAdapter(makeHardware: { _ in EndSoundHardwareFake(log: log) },
            deactivateSession: { log.add("release") }, endSound: EndSoundFake(log: log))
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/discard.m4a"))
        log.clear()
        await adapter.discard()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(log.values, ["close", "release"])
    }

    // Break: a recording that breaks ends without telling the wearer.
    func testBrokenCaptureIsHeard() async throws {
        let log = EventLog(), hardware = EndSoundHardwareFake(log: log)
        let released = expectation(description: "session released")
        let adapter = AVAudioRecorderAdapter(makeHardware: { _ in hardware },
            deactivateSession: { log.add("release"); released.fulfill() }, endSound: EndSoundFake(log: log))
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/broken.m4a"))
        log.clear()
        hardware.breakDown()
        await adapter.discard()
        await fulfillment(of: [released], timeout: 2)
        XCTAssertEqual(log.values, ["close", "sound", "silence", "release"])
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var values: [String] { lock.withLock { entries } }
    func add(_ value: String) { lock.withLock { entries.append(value) } }
    func clear() { lock.withLock { entries = [] } }
}

private final class EndSoundFake: EndSound {
    private let log: EventLog
    private let duration: TimeInterval
    init(log: EventLog, duration: TimeInterval = 0.02) { self.log = log; self.duration = duration }
    func begin() -> TimeInterval? { log.add("sound"); return duration }
    func stop() { log.add("silence") }
}

private final class EndSoundHardwareFake: AudioRecorderHardware, @unchecked Sendable {
    private let log: EventLog
    private var handler: (@Sendable (AudioRecorderHardwareEvent) -> Void)?
    private(set) var isRecording = false
    let elapsedTime: TimeInterval = 2
    let peakPowerDBFS: Float = -12
    init(log: EventLog) { self.log = log }
    func setEventHandler(_ handler: @escaping @Sendable (AudioRecorderHardwareEvent) -> Void) { self.handler = handler }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { isRecording = true; return true }
    func updateMeters() {}
    func stop() {
        isRecording = false
        log.add("close")
        handler?(.finished(successfully: true))
    }
    func deleteRecording() -> Bool { true }
    func breakDown() { handler?(.failed) }
}

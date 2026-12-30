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

    // Break: capture goes quiet before the sound, so that iOS refuses it in the background, or the
    // sound gets into the file, or the session is released too early, or the Note waits for the sound.
    func testSoundPlaysAfterTheFileIsCompleteAndWhileTheMicrophoneStillRuns() async throws {
        let log = EventLog(), sound = EndSoundFake(log: log, duration: 0.3)
        let adapter = makeAdapter(log: log, sound: sound)
        let events = await adapter.events()
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/end-sound.m4a"))
        XCTAssertEqual(log.values, ["prepare", "record", "load"])
        log.clear()
        try await adapter.stop()
        for await event in events { if case .encoderCompleted = event { break } }
        XCTAssertFalse(log.values.contains("release"), "The Note must not wait for the sound")
        await adapter.waitUntilSessionIsReleased()
        XCTAssertEqual(log.values, ["finish", "sound", "silence", "close", "release"])
    }

    // Break: a headset that is not used by capture stays silent, or the category changes under a running microphone.
    func testSoundWithoutAHeadsetRouteDuringCaptureIsTriedAgainAfterwards() async throws {
        let log = EventLog(), sound = EndSoundFake(log: log)
        sound.reachesHeadsetDuringCapture = false
        let adapter = makeAdapter(log: log, sound: sound)
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/no-route.m4a"))
        log.clear()
        try await adapter.stop()
        await adapter.waitUntilSessionIsReleased()
        XCTAssertEqual(log.values, ["finish", "close", "sound afterwards", "silence", "release"])
    }

    // Break: the switched-off sound changes how capture ends.
    func testWithoutTheSoundCaptureEndsAtOnce() async throws {
        let log = EventLog(), sound = EndSoundFake(log: log)
        sound.enabled = false
        let adapter = makeAdapter(log: log, sound: sound)
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/off.m4a"))
        log.clear()
        try await adapter.stop()
        await adapter.waitUntilSessionIsReleased()
        XCTAssertEqual(log.values.filter { $0 != "silence" }, ["close", "release"])
    }

    // Break: an App Intent returns while the session is active, and iOS ends the app before the sound is heard.
    func testWaitingEndsWithTheReleaseAndNeverTakesLong() async throws {
        let log = EventLog(), adapter = makeAdapter(log: log, sound: EndSoundFake(log: log, duration: 30))
        await adapter.waitUntilSessionIsReleased()
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/long-sound.m4a"))
        log.clear()
        try await adapter.stop()
        let begin = Date()
        await adapter.waitUntilSessionIsReleased()
        XCTAssertEqual(Date().timeIntervalSince(begin), 2.2, accuracy: 0.8)
        XCTAssertEqual(log.values, ["finish", "sound", "silence", "close", "release"])
    }

    // Break: a capture started during the sound loses its audio session or shares the microphone with the last one.
    func testNewCaptureCutsTheSoundShortAndKeepsTheSession() async throws {
        let log = EventLog(), adapter = makeAdapter(log: log, sound: EndSoundFake(log: log, duration: 0.2))
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/first.m4a"))
        log.clear()
        try await adapter.stop()
        while !log.values.contains("sound") { try await Task.sleep(for: .milliseconds(5)) }
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/second.m4a"))
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(log.values, ["finish", "sound", "silence", "close", "prepare", "record", "load"])
        await adapter.discard()
    }

    // Break: the first recording's release cuts the sound of a short second one.
    func testEachRecordingKeepsItsOwnSound() async throws {
        let log = EventLog(), adapter = makeAdapter(log: log, sound: EndSoundFake(log: log, duration: 0.4))
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/first.m4a"))
        try await adapter.stop()
        while !log.values.contains("sound") { try await Task.sleep(for: .milliseconds(5)) }
        try await Task.sleep(for: .milliseconds(250))
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/second.m4a"))
        log.clear()
        try await adapter.stop()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(log.values, ["finish", "sound"])
        await adapter.waitUntilSessionIsReleased()
        XCTAssertEqual(log.values, ["finish", "sound", "silence", "close", "release"])
    }

    // Break: discarding sounds like saving.
    func testDiscardIsSilent() async throws {
        let log = EventLog(), adapter = makeAdapter(log: log, sound: EndSoundFake(log: log))
        try await adapter.start(at: URL(fileURLWithPath: "/tmp/discard.m4a"))
        log.clear()
        await adapter.discard()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(log.values.filter { $0 != "silence" }, ["close", "release"])
    }

    // Break: a recording that breaks ends without telling the wearer.
    func testBrokenCaptureIsHeard() async throws {
        for ending in ["during capture", "while completing the file"] {
            let log = EventLog(), hardware = EndSoundHardwareFake(log: log)
            let adapter = makeAdapter(log: log, sound: EndSoundFake(log: log), hardware: hardware)
            try await adapter.start(at: URL(fileURLWithPath: "/tmp/broken.m4a"))
            log.clear()
            if ending == "during capture" { hardware.breakDown() }
            else { hardware.completes = false; try await adapter.stop() }
            await adapter.discard()
            await adapter.waitUntilSessionIsReleased()
            XCTAssertEqual(log.values, ["finish", "sound", "silence", "close", "release"], ending)
        }
    }

    private func makeAdapter(log: EventLog, sound: EndSoundFake,
                             hardware: EndSoundHardwareFake? = nil) -> AVAudioRecorderAdapter {
        AVAudioRecorderAdapter(makeHardware: { _ in hardware ?? EndSoundHardwareFake(log: log) },
            deactivateSession: { log.add("release") }, endSound: sound)
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    var values: [String] { lock.withLock { entries } }
    func add(_ value: String) { lock.withLock { entries.append(value) } }
    func clear() { lock.withLock { entries = [] } }
}

private final class EndSoundFake: EndSound, @unchecked Sendable {
    private let log: EventLog
    private let duration: TimeInterval
    private let lock = NSLock()
    private var active = false
    var enabled = true
    var reachesHeadsetDuringCapture = true
    init(log: EventLog, duration: TimeInterval = 0.02) { self.log = log; self.duration = duration }
    var isActive: Bool { lock.withLock { active } }
    func prepare() { lock.withLock { active = enabled }; log.add("prepare") }
    func load() { log.add("load") }
    func begin(capturing: Bool) -> TimeInterval? {
        guard isActive, !capturing || reachesHeadsetDuringCapture else { return nil }
        log.add(capturing ? "sound" : "sound afterwards")
        return duration
    }
    func stop() {
        if lock.withLock({ defer { active = false }; return active }) { log.add("silence") }
    }
}

private final class EndSoundHardwareFake: AudioRecorderHardware, @unchecked Sendable {
    private let log: EventLog
    private var handler: (@Sendable (AudioRecorderHardwareEvent) -> Void)?
    private(set) var isRecording = false
    var completes = true
    let elapsedTime: TimeInterval = 2
    let peakPowerDBFS: Float = -12
    init(log: EventLog) { self.log = log }
    func setEventHandler(_ handler: @escaping @Sendable (AudioRecorderHardwareEvent) -> Void) { self.handler = handler }
    func prepareToRecord() -> Bool { true }
    func record() -> Bool { isRecording = true; log.add("record"); return true }
    func updateMeters() {}
    func finish() {
        isRecording = false
        log.add("finish")
        handler?(.finished(successfully: completes))
    }
    func stop() {
        log.add("close")
        guard isRecording else { return }
        isRecording = false
        handler?(.finished(successfully: completes))
    }
    func deleteRecording() -> Bool { true }
    func breakDown() { handler?(.failed) }
}

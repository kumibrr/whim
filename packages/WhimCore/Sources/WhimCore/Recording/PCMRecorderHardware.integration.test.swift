import AVFoundation
import XCTest
@testable import WhimCore

final class PCMRecorderHardwareIntegrationTests: XCTestCase {
    #if DEBUG
    func testCaptureLatencyObservesStartedInputAndFirstEncodedBuffer() throws {
        let input = FixturePCMInput()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        CaptureLatencyProbe.shared.begin()
        let hardware = PCMRecorderHardware(url: url, input: input)
        XCTAssertTrue(hardware.prepareToRecord())
        XCTAssertTrue(hardware.record())
        defer { hardware.stop() }
        input.send(try buffer(frequency: 800))
        let timing = CaptureLatencyProbe.shared.snapshot()
        let started = try XCTUnwrap(timing[.audioEngineStarted])
        let encoded = try XCTUnwrap(timing[.firstEncodedBuffer])
        XCTAssertLessThanOrEqual(started, encoded)
    }
    #endif

    func testCapturedPCMChangesToneWithoutDependingOnVolume() throws {
        let input = FixturePCMInput()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let hardware = PCMRecorderHardware(url: url, input: input)
        XCTAssertTrue(hardware.prepareToRecord())
        XCTAssertTrue(hardware.record())
        defer { hardware.stop() }
        input.send(try buffer(frequency: 200))
        let low = try XCTUnwrap(hardware.signal)
        input.send(try buffer(frequency: 1600))
        let high = try XCTUnwrap(hardware.signal)
        XCTAssertEqual(low.peakPowerDBFS, high.peakPowerDBFS, accuracy: 0.5)
        XCTAssertGreaterThan(high.tone - low.tone, 0.4)
    }

    func testAdapterPublishesMeasuredToneAndFinalizesPlayableMonoAAC() async throws {
        let input = FixturePCMInput()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let adapter = AVAudioRecorderAdapter(makeHardware: { PCMRecorderHardware(url: $0, input: input) })
        let events = await adapter.events()
        try await adapter.start(at: url)
        for _ in 0..<10 { input.send(try buffer(frequency: 800)) }
        try await adapter.stop()
        var gotTone = false
        for await event in events {
            if case .failure = event { return XCTFail("Unexpected capture failure") }
            if case .signal(let value) = event { gotTone = value.tone > 0.5 }
            if case .encoderCompleted(let duration, _) = event {
                XCTAssertEqual(duration, 1, accuracy: 0.02)
                break
            }
        }
        XCTAssertTrue(gotTone, "The recorder must publish tone from the actual saved input")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let audio = try AVAudioFile(forReading: url)
        XCTAssertEqual(audio.processingFormat.sampleRate, 16000)
        XCTAssertEqual(audio.processingFormat.channelCount, 1)
        XCTAssertEqual(audio.fileFormat.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
        XCTAssertEqual(Double(audio.length) / audio.processingFormat.sampleRate, 1, accuracy: 0.05)
        let decoded = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 16000))
        try audio.read(into: decoded)
        let samples = Array(UnsafeBufferPointer(start: try XCTUnwrap(decoded.floatChannelData)[0], count: Int(decoded.frameLength)))
        XCTAssertGreaterThan(RecordingSignal.measure(samples, sampleRate: 16000).peakPowerDBFS, -10)
    }

    // Break: the end sound, which plays while the microphone still runs, gets into the recording.
    func testNothingReachesTheFileAfterItIsComplete() throws {
        let input = FixturePCMInput(), completions = Counter()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let hardware = PCMRecorderHardware(url: url, input: input)
        hardware.setEventHandler { if case .finished(true) = $0 { completions.add() } }
        XCTAssertTrue(hardware.prepareToRecord())
        XCTAssertTrue(hardware.record())
        for _ in 0..<10 { input.send(try buffer(frequency: 800)) }
        hardware.finish()
        let complete = try Data(contentsOf: url)
        XCTAssertFalse(input.stopped, "The microphone must keep the app's audio running")
        for _ in 0..<10 { input.send(try buffer(frequency: 800)) }
        hardware.stop()
        XCTAssertTrue(input.stopped)
        XCTAssertEqual(try Data(contentsOf: url), complete)
        XCTAssertEqual(hardware.elapsedTime, 1, accuracy: 0.02)
        XCTAssertEqual(completions.value, 1)
    }

    // Break: the noise in the headset claims a recording although nothing reaches the file.
    func testOnlyAudioInTheFileCountsAsWritten() throws {
        let input = FixturePCMInput(), written = WriteCounter()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let hardware = PCMRecorderHardware(url: url, input: input, onWrite: { written.add() })
        XCTAssertTrue(hardware.prepareToRecord())
        XCTAssertTrue(hardware.record())
        XCTAssertEqual(written.count, 0)
        input.send(try buffer(frequency: 440))
        XCTAssertEqual(written.count, 1)
        hardware.stop()
        input.send(try buffer(frequency: 440))
        XCTAssertEqual(written.count, 1)
    }

    func testFailedInputStartReleasesInputAndClosesTheWriter() throws {
        let input = FixturePCMInput()
        input.failStart = true
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let hardware = PCMRecorderHardware(url: url, input: input)
        XCTAssertTrue(hardware.prepareToRecord())
        XCTAssertFalse(hardware.record())
        XCTAssertFalse(hardware.isRecording)
        XCTAssertTrue(input.stopped)
    }

    func testInputInterruptionUsesRecoverableInterruptionPath() async throws {
        let input = FixturePCMInput()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let adapter = AVAudioRecorderAdapter(makeHardware: { PCMRecorderHardware(url: $0, input: input) })
        let events = await adapter.events()
        try await adapter.start(at: url)
        input.interrupt()
        var iterator = events.makeAsyncIterator()
        let event = await iterator.next()
        XCTAssertEqual(event, .interruption)
        await adapter.discard()
    }

    func testBriefSpeechBeforeSilenceStillCountsAsMeaningfulCapture() async throws {
        let input = FixturePCMInput()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let adapter = AVAudioRecorderAdapter(makeHardware: { PCMRecorderHardware(url: $0, input: input) })
        let events = await adapter.events()
        try await adapter.start(at: url)
        input.send(try buffer(frequency: 800))
        input.send(try buffer(frequency: 0))
        input.send(try buffer(frequency: 0))
        try await adapter.stop()
        for await event in events {
            if case .failure = event { return XCTFail("Unexpected capture failure") }
            if case .encoderCompleted(_, let peak) = event {
                XCTAssertGreaterThan(peak, -10, "Quiet ending must not erase the earlier speech peak")
                break
            }
        }
    }

    // Break: AirPods switch their sample rate mid-recording and the writer rejects every later buffer.
    func testInputFormatChangeContinuesTheSameRecording() async throws {
        let input = FixturePCMInput()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let adapter = AVAudioRecorderAdapter(makeHardware: { PCMRecorderHardware(url: $0, input: input) })
        let events = await adapter.events()
        try await adapter.start(at: url)
        for _ in 0..<5 { input.send(try buffer(frequency: 800, sampleRate: 24000)) }
        for _ in 0..<5 { input.send(try buffer(frequency: 800, sampleRate: 48000)) }
        try await adapter.stop()
        for await event in events {
            if case .failure = event { return XCTFail("A new input format must not end capture") }
            if case .encoderCompleted(let duration, _) = event {
                XCTAssertEqual(duration, 1, accuracy: 0.02)
                break
            }
        }
        let audio = try AVAudioFile(forReading: url)
        XCTAssertEqual(Double(audio.length) / audio.processingFormat.sampleRate, 1, accuracy: 0.05)
    }

    // Break: AirPods stop delivering audio without any notification and recording freezes.
    func testStalledInputRestartsAndContinuesTheSameRecording() async throws {
        let inputs = [FixturePCMInput(), FixturePCMInput()]
        let made = InputSequence(inputs)
        let interrupted = expectation(description: "interruption"); interrupted.isInverted = true
        let restarted = expectation(description: "restart")
        inputs[1].onStart = { restarted.fulfill() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let hardware = PCMRecorderHardware(url: url, input: RestartingPCMInput(stallTimeout: 0.2) { made.next() })
        hardware.setEventHandler { if case .interrupted = $0 { interrupted.fulfill() } }
        XCTAssertTrue(hardware.prepareToRecord())
        XCTAssertTrue(hardware.record())
        inputs[0].send(try buffer(frequency: 800, sampleRate: 24000))
        await fulfillment(of: [restarted], timeout: 5)
        XCTAssertTrue(inputs[0].stopped)
        inputs[1].send(try buffer(frequency: 800, sampleRate: 48000))
        XCTAssertEqual(hardware.elapsedTime, 0.2, accuracy: 0.001)
        hardware.stop()
        await fulfillment(of: [interrupted], timeout: 0.5)
        XCTAssertTrue(inputs[1].stopped)
    }

    // Break: switching the microphone reconfigures the engine and ends the recording.
    func testReconfiguredInputRestartsAndContinuesTheSameRecording() async throws {
        let inputs = [FixturePCMInput(), FixturePCMInput()]
        let made = InputSequence(inputs)
        let interrupted = expectation(description: "interruption"); interrupted.isInverted = true
        let restarted = expectation(description: "restart")
        inputs[1].onStart = { restarted.fulfill() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        // The long timeout proves that the reconfiguration, not the stall check, restarts the input.
        let hardware = PCMRecorderHardware(url: url, input: RestartingPCMInput(stallTimeout: 60) { made.next() })
        hardware.setEventHandler { if case .interrupted = $0 { interrupted.fulfill() } }
        XCTAssertTrue(hardware.prepareToRecord())
        XCTAssertTrue(hardware.record())
        for _ in 0..<5 { inputs[0].send(try buffer(frequency: 800, sampleRate: 48000)) }
        inputs[0].interrupt()
        await fulfillment(of: [restarted], timeout: 5)
        for _ in 0..<5 { inputs[1].send(try buffer(frequency: 800, sampleRate: 24000)) }
        hardware.stop()
        await fulfillment(of: [interrupted], timeout: 0.3)
        let audio = try AVAudioFile(forReading: url)
        XCTAssertEqual(Double(audio.length) / audio.processingFormat.sampleRate, 1, accuracy: 0.05)
    }

    // Break: a microphone that cannot be restarted leaves a frozen recording open.
    func testInputThatCannotRestartUsesTheInterruptionPath() async throws {
        let first = FixturePCMInput()
        let made = InputSequence([first] + (0..<RestartingPCMInput.maximumRestarts).map { _ in let input = FixturePCMInput(); input.failStart = true; return input })
        let interrupted = expectation(description: "interruption")
        let prepared = expectation(description: "restart preparation"); prepared.expectedFulfillmentCount = RestartingPCMInput.maximumRestarts
        let input = RestartingPCMInput(stallTimeout: 0.05, beforeRestart: { prepared.fulfill() }) { made.next() }
        try input.start(receive: { _ in }, interruption: { interrupted.fulfill() })
        await fulfillment(of: [prepared, interrupted], timeout: 5)
        XCTAssertTrue(first.stopped)
        XCTAssertEqual(made.remaining, 0, "Every restart must be tried before capture ends")
        input.stop()
    }

    // Break: a phone call or Siri takes the microphone and the restart tries to win it back.
    func testSessionInterruptionStopsRestarting() async throws {
        let first = FixturePCMInput()
        let made = InputSequence([first])
        let restarted = expectation(description: "restart"); restarted.isInverted = true
        let input = RestartingPCMInput(stallTimeout: 0.05, beforeRestart: { restarted.fulfill() }) { made.next() }
        try input.start(receive: { _ in }, interruption: {})
        first.send(try buffer(frequency: 800))
        input.sessionInterrupted()
        first.interrupt()
        await fulfillment(of: [restarted], timeout: 0.5)
        input.stop()
        XCTAssertTrue(first.stopped)
    }

    // Break: a call that arrives while a restart is preparing still gets a new microphone input.
    func testSessionInterruptionDuringRestartOpensNoInput() async throws {
        let first = FixturePCMInput(), second = FixturePCMInput()
        let made = InputSequence([first, second])
        let preparing = expectation(description: "restart preparation")
        let resume = DispatchSemaphore(value: 0)
        let input = RestartingPCMInput(stallTimeout: 60, beforeRestart: { preparing.fulfill(); resume.wait() }) { made.next() }
        try input.start(receive: { _ in }, interruption: {})
        first.interrupt()
        await fulfillment(of: [preparing], timeout: 5)
        input.sessionInterrupted()
        resume.signal()
        input.stop()
        XCTAssertEqual(made.remaining, 1)
    }

    // Break: Stop during a restart leaves a microphone running or appends audio after the file closed.
    func testStopDuringRestartClosesTheNewInput() async throws {
        let first = FixturePCMInput(), second = FixturePCMInput()
        let made = InputSequence([first, second])
        let preparing = expectation(description: "restart preparation")
        let finished = expectation(description: "finished once"); finished.assertForOverFulfill = true
        let resume = DispatchSemaphore(value: 0)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let hardware = PCMRecorderHardware(url: url, input: RestartingPCMInput(stallTimeout: 60,
            beforeRestart: { preparing.fulfill(); resume.wait() }) { made.next() })
        hardware.setEventHandler { if case .finished(true) = $0 { finished.fulfill() } }
        XCTAssertTrue(hardware.prepareToRecord())
        XCTAssertTrue(hardware.record())
        first.send(try buffer(frequency: 800))
        nonisolated(unsafe) let late = try buffer(frequency: 800)
        // The new input delivers audio at once, but only after Stop was requested.
        second.onStart = { [unowned second] in second.send(late) }
        first.interrupt()
        await fulfillment(of: [preparing], timeout: 5)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { resume.signal() }
        hardware.stop()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertTrue(second.stopped)
        XCTAssertEqual(hardware.elapsedTime, 0.1, accuracy: 0.001)
        let audio = try AVAudioFile(forReading: url)
        XCTAssertEqual(Double(audio.length) / audio.processingFormat.sampleRate, 0.1, accuracy: 0.05)
    }

    // Break: a Bluetooth microphone that needs a second to deliver its first buffer is restarted.
    func testSlowFirstBufferIsNotAStall() async throws {
        let first = FixturePCMInput()
        let restarted = expectation(description: "restart"); restarted.isInverted = true
        let input = RestartingPCMInput(stallTimeout: 0.2, beforeRestart: { restarted.fulfill() }) { first }
        try input.start(receive: { _ in }, interruption: {})
        await fulfillment(of: [restarted], timeout: 0.7)
        input.stop()
    }

    // Break: the saved recording and the shown time disagree after a gap.
    func testElapsedTimeMatchesTheSavedFileAfterAGap() async throws {
        let inputs = [FixturePCMInput(), FixturePCMInput()]
        let made = InputSequence(inputs)
        let restarted = expectation(description: "restart")
        inputs[1].onStart = { restarted.fulfill() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let hardware = PCMRecorderHardware(url: url, input: RestartingPCMInput(stallTimeout: 0.3) { made.next() })
        XCTAssertTrue(hardware.prepareToRecord())
        XCTAssertTrue(hardware.record())
        for _ in 0..<5 { inputs[0].send(try buffer(frequency: 800, sampleRate: 48000)) }
        await fulfillment(of: [restarted], timeout: 5)
        for _ in 0..<5 { inputs[1].send(try buffer(frequency: 800, sampleRate: 24000)) }
        hardware.stop()
        let audio = try AVAudioFile(forReading: url)
        XCTAssertEqual(hardware.elapsedTime, 1, accuracy: 0.001)
        XCTAssertEqual(Double(audio.length) / audio.processingFormat.sampleRate, hardware.elapsedTime, accuracy: 0.05)
    }

    private func buffer(frequency: Double, sampleRate: Double = 48000) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleRate / 10)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for i in 0..<Int(buffer.frameLength) { samples[i] = Float(0.5 * sin(2 * .pi * frequency * Double(i) / sampleRate)) }
        return buffer
    }
}

private final class WriteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}

private final class InputSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var inputs: [FixturePCMInput]
    init(_ inputs: [FixturePCMInput]) { self.inputs = inputs }
    var remaining: Int { lock.withLock { inputs.count } }
    func next() -> any PCMInput { lock.withLock { inputs.isEmpty ? FixturePCMInput() : inputs.removeFirst() } }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

private final class FixturePCMInput: PCMInput, @unchecked Sendable {
    var onStart: (@Sendable () -> Void)?
    var failStart = false
    var stopped = false
    private var interruption: (@Sendable () -> Void)?
    private var receive: (@Sendable (AVAudioPCMBuffer) -> Void)?
    func start(receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void, interruption: @escaping @Sendable () -> Void) throws { self.receive = receive; self.interruption = interruption; if failStart { throw AVAudioRecorderAdapterError.couldNotStart }; onStart?() }
    func stop() { stopped = true; receive = nil }
    func interrupt() { interruption?() }
    func send(_ buffer: AVAudioPCMBuffer) { receive?(buffer) }
}

import XCTest

@MainActor
final class WatchRecordingUITests: XCTestCase {
    func testWatchControlOpensTheRecorderAndStartsCapture() throws {
        guard #available(watchOS 26, *) else { throw XCTSkip("Watch controls require watchOS 26") }
        let app = XCUIApplication()
        // Suppress icon-launch capture to exercise the control's app-side intent.
        app.launchArguments = WatchUITestConfiguration.arguments + [
            "-WhimCaptureURL", "other://record", "-WhimWatchControlIntent",
        ]
        app.launch()
        XCTAssertTrue(app.buttons["watch-stop"].waitForExistence(timeout: 15))
    }

    func testRecordShortcutStartsOnceAndSilenceSavesAndSends() async throws {
        let base = try XCTUnwrap(ProcessInfo.processInfo.environment["WHIM_WATCH_WEBHOOK_URL"])
        var reset = URLRequest(url: URL(string: base + "/reset")!)
        reset.httpMethod = "POST"
        _ = try await URLSession.shared.data(for: reset)
        let app = XCUIApplication()
        // Suppress normal icon-launch capture so only the shortcut can start a session.
        app.launchArguments = WatchUITestConfiguration.arguments + ["-WhimWatchConfigured",
            "-WhimCaptureURL", "other://record", "-WhimRecordIntent",
            "-WhimFixtureWebhookURL", base + "/receive", "-WhimFixtureMeterSequence", "speech-then-silence"]
        app.launch()
        XCTAssertTrue(app.buttons["watch-stop"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.buttons["watch-record"].waitForExistence(timeout: 20), "Silence must return capture to idle")
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["Sent"].waitForExistence(timeout: 10))
        let (data, _) = try await URLSession.shared.data(from: URL(string: base + "/state")!)
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let received = try XCTUnwrap(state["received"] as? [[String: Any]])
        XCTAssertEqual(received.count, 1)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "watch-note-")).count, 1)
    }

    // Exercise the controls targeted by the primary hand gesture. Actual finger
    // recognition is covered in physical/watch-capture.e2e.test.md: watchOS 27
    // simulator gesture injection also fails for a plain primary-action Button.
    func testCaptureControlStopsStartsAndSavesWithoutScrolling() {
        let app = XCUIApplication()
        app.launchArguments = WatchUITestConfiguration.arguments
        app.launch()
        XCTAssertTrue(app.buttons["watch-stop"].waitForExistence(timeout: 15))

        // Exercise the glass control outside the central symbol's bounds.
        app.buttons["watch-stop"].coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        let record = app.buttons["watch-record"]
        XCTAssertTrue(record.waitForExistence(timeout: 10))
        XCTAssertTrue(record.isHittable)

        record.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        let stop = app.buttons["watch-stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        XCTAssertTrue(stop.isHittable)

        stop.tap()
        XCTAssertTrue(record.waitForExistence(timeout: 10))
        XCTAssertTrue(record.isHittable)
        app.swipeUp()
        XCTAssertTrue(app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "watch-note-")
        ).firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "watch-note-")
        ).count, 2)
    }

    func testPreparationErrorCanBeResolvedWithoutRelaunching() throws {
        guard let fixturePath = ProcessInfo.processInfo.environment["WHIM_WATCH_FIXTURE_AUDIO"] else {
            throw XCTSkip("Runner-provided audio fixture is required")
        }
        let source = URL(fileURLWithPath: fixturePath)
        let delayed = source.deletingLastPathComponent().appendingPathComponent("delayed-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: delayed) }
        let app = XCUIApplication()
        app.launchArguments = ["-WhimWatchTestID", UUID().uuidString, "-WhimFixtureAudio", delayed.path]
        app.launch()
        let action = app.buttons["startup-error"]
        guard action.waitForExistence(timeout: 10) else { return XCTFail("The preparation error card must be a distinct button") }
        XCTAssertTrue(action.label.contains("could not prepare recording"))
        XCTAssertFalse(app.buttons["watch-stop"].exists)
        try FileManager.default.copyItem(at: source, to: delayed)
        action.tap()
        XCTAssertTrue(app.buttons["watch-stop"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["startup-error"].exists)
        app.buttons["watch-stop"].tap()
    }

    func testLaunchCapturesAndStopSavesLocallyWithoutConfiguration() {
        let app = XCUIApplication()
        app.launchArguments = WatchUITestConfiguration.arguments
        app.launch()
        XCTAssertTrue(app.buttons["watch-stop"].waitForExistence(timeout: 15))
        let waveform = app.descendants(matching: .any)["watch-waveform"].firstMatch
        XCTAssertTrue(waveform.exists)
        XCTAssertTrue(app.staticTexts["watch-recorder"].exists)
        // The mark sits in its own band between the elapsed time and the control.
        XCTAssertLessThanOrEqual(app.staticTexts["watch-elapsed"].frame.maxY, waveform.frame.minY)
        XCTAssertLessThanOrEqual(waveform.frame.maxY, app.buttons["watch-stop"].frame.minY)
        let controlFrame = app.buttons["watch-stop"].frame
        XCTAssertEqual(controlFrame.width, 72)
        XCTAssertEqual(controlFrame.height, 72)
        let headerBottom = app.staticTexts["watch-elapsed"].frame.maxY
        let historyHeading = app.navigationBars["Previous Notes"]
        XCTAssertTrue(!historyHeading.exists
            || historyHeading.frame.minY >= app.windows.firstMatch.frame.maxY - 2)
        app.buttons["watch-stop"].tap()
        XCTAssertTrue(app.buttons["watch-record"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["watch-recent-notes"].exists)
        // Idle keeps the same layout, so the mark travels in place rather than jumping.
        XCTAssertEqual(app.buttons["watch-record"].frame, controlFrame)
        XCTAssertGreaterThanOrEqual(waveform.frame.minY, headerBottom)
        XCTAssertLessThanOrEqual(waveform.frame.maxY, app.buttons["watch-record"].frame.minY)
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["Setup required"].waitForExistence(timeout: 10))
    }
}

extension WatchRecordingUITests {
    func testPreviousNotesTitleUsesNavigationToolbar() {
        let app = XCUIApplication()
        app.launchArguments = WatchUITestConfiguration.arguments
        app.launch()
        XCTAssertTrue(app.buttons["watch-stop"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.navigationBars["Previous Notes"].exists)
        app.buttons["watch-stop"].tap()

        app.swipeUp()
        let notesToolbar = app.navigationBars["Previous Notes"]
        XCTAssertTrue(notesToolbar.waitForExistence(timeout: 5))
        let firstNote = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "watch-note-")
        ).firstMatch
        XCTAssertTrue(firstNote.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(firstNote.frame.minY - notesToolbar.frame.maxY, 44)
    }

    func testPartialScrollSpringsBackWithoutLeavingEmptySpace() {
        let app = XCUIApplication()
        app.launchArguments = WatchUITestConfiguration.arguments
        app.launch()
        XCTAssertTrue(app.buttons["watch-stop"].waitForExistence(timeout: 10))
        app.buttons["watch-stop"].tap()

        let recordButton = app.buttons["watch-record"]
        XCTAssertTrue(recordButton.waitForExistence(timeout: 5))
        let restingMidY = recordButton.frame.midY
        let window = app.windows.firstMatch
        let historyHeading = app.navigationBars["Previous Notes"]
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
            .press(forDuration: 0.1,
                thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))

        let settledOnFullPage = expectation(for: NSPredicate { _, _ in
            let captureIsFullPage = abs(recordButton.frame.midY - restingMidY) <= 2
                && (!historyHeading.exists || historyHeading.frame.minY >= window.frame.maxY - 2)
            let historyIsFullPage = historyHeading.exists
                && recordButton.frame.maxY <= window.frame.minY + 2
                && window.frame.intersects(historyHeading.frame)
            return captureIsFullPage || historyIsFullPage
        }, evaluatedWith: nil)
        wait(for: [settledOnFullPage], timeout: 5)
    }

    func testCaptureAndHistorySettleOnOppositeFullPages() {
        let app = XCUIApplication()
        app.launchArguments = WatchUITestConfiguration.arguments
        app.launch()
        XCTAssertTrue(app.buttons["watch-stop"].waitForExistence(timeout: 10))
        app.buttons["watch-stop"].tap()
        let recordButton = app.buttons["watch-record"]
        XCTAssertTrue(recordButton.waitForExistence(timeout: 5))
        let restingMidY = recordButton.frame.midY
        let window = app.windows.firstMatch
        let historyHeading = app.navigationBars["Previous Notes"]

        app.swipeUp()
        let historyIsFullPage = expectation(for: NSPredicate { _, _ in
            historyHeading.exists
                && recordButton.frame.maxY <= window.frame.minY + 2
                && window.frame.intersects(historyHeading.frame)
        }, evaluatedWith: nil)
        wait(for: [historyIsFullPage], timeout: 5)

        app.swipeDown()
        let captureIsFullPage = expectation(for: NSPredicate { _, _ in
            abs(recordButton.frame.midY - restingMidY) <= 2
                && (!historyHeading.exists || historyHeading.frame.minY >= window.frame.maxY - 2)
        }, evaluatedWith: nil)
        wait(for: [captureIsFullPage], timeout: 5)
    }

    func testUndecidedMicrophoneUsesNeutralContinueAction() {
        let app = XCUIApplication()
        // Use the real permission boundary; fixture launches pre-grant microphone access.
        app.resetAuthorizationStatus(for: .microphone)
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.buttons["Continue"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Allow microphone"].exists)
        XCTAssertFalse(app.buttons["watch-stop"].exists)
    }

    func testDeniedMicrophoneShowsExplanationWithoutStartingCapture() {
        let app = XCUIApplication()
        app.launchArguments = WatchUITestConfiguration.arguments + ["-WhimWatchMicrophoneDenied"]
        app.launch()
        let message = app.buttons["startup-error"]
        guard message.waitForExistence(timeout: 10) else { return XCTFail("The entire error card must be a button") }
        XCTAssertTrue(message.label.lowercased().contains("microphone access"))
        let action = app.buttons["startup-error"]
        XCTAssertTrue(action.exists)
        XCTAssertLessThan(action.frame.midY, app.windows.firstMatch.frame.midY)
        XCTAssertLessThan(action.frame.height, app.windows.firstMatch.frame.height * 0.30)
        XCTAssertFalse(app.buttons["startup-error-action"].exists)
        XCTAssertFalse(app.buttons["watch-stop"].exists)
        let appearance = XCTAttachment(screenshot: app.screenshot())
        appearance.name = "Compact tappable error card"
        appearance.lifetime = .keepAlways
        add(appearance)
        action.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.15)).tap()
        XCTAssertTrue(app.staticTexts["On Apple Watch, open Settings > Privacy & Security > Microphone and allow Whim."].waitForExistence(timeout: 5))
        app.buttons["Check again"].tap()
        XCTAssertTrue(app.buttons["startup-error"].waitForExistence(timeout: 5))
    }

    func testDiscardImmediatelyLeavesNoNote() {
        let app = XCUIApplication()
        app.launchArguments = WatchUITestConfiguration.arguments
        app.launch()
        XCTAssertTrue(app.buttons["watch-discard"].waitForExistence(timeout: 10))
        let discard = app.buttons["watch-discard"]
        XCTAssertGreaterThanOrEqual(discard.frame.width, 100)
        XCTAssertGreaterThanOrEqual(discard.frame.height, 44)
        // The controls must remain adjacent so Discard can morph from the capture button.
        if #available(watchOS 26, *) {
            XCTAssertLessThanOrEqual(discard.frame.minY - app.buttons["watch-stop"].frame.maxY, 12)
        }
        discard.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["watch-record"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Discard Recording"].exists)
        app.buttons["watch-record"].tap()
        XCTAssertTrue(discard.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["watch-record"].exists)
        discard.tap()
        XCTAssertTrue(app.buttons["watch-record"].waitForExistence(timeout: 5))
        XCTAssertFalse(discard.exists)
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["No Notes yet"].waitForExistence(timeout: 5))
    }

    func testForegroundRestoresCaptureAndDoesNotRestartAfterStop() {
        let app = XCUIApplication()
        app.launchArguments = WatchUITestConfiguration.arguments
        app.launch()
        XCTAssertTrue(app.buttons["watch-stop"].waitForExistence(timeout: 10))
        app.swipeUp()
        XCTAssertTrue(app.staticTexts["No Notes yet"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["watch-stop"].waitForExistence(timeout: 5))
        app.swipeDown()
        app.buttons["watch-stop"].tap()
        XCTAssertTrue(app.buttons["watch-record"].waitForExistence(timeout: 5))
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["watch-record"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["watch-stop"].exists)
    }
}

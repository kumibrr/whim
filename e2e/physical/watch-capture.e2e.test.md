# Independent Apple Watch capture acceptance

Run on a signed watchOS 11+ physical Watch with the companion iPhone disconnected.
Record device/watchOS version, build, elapsed times, and observed results. These cases
block release even when the deterministic Watch model and installed-app suites pass.

1. Grant microphone permission, quit, then deliberately launch Whim. Expect one
   Recording Session, immediate elapsed progress, and a distinct start haptic.
2. Lower the wrist for at least 60 seconds while speaking. Raise it and reopen Whim.
   Expect the same active recorder and continuous audible content. Stop, play the
   local Note, and verify both pre/post wrist-down speech. Confirm Setup required
   without configuration and Queued with configuration while offline.
3. Start again and remain wrist-down through five minutes. Expect the warning haptic
   near the limit and one safely finalized, playable Note at the limit. Reopening
   must not start another capture; use Record deliberately to start again.
4. Interrupt capture with Siri, a call, and an audio-route change. For interruptions,
   expect playable audio preserved and no automatic microphone resume. Verify a new
   deliberate Record command works afterward.
5. Play a recent Note on supported Watch speaker/headphone routes. Verify audio,
   Stop Playback, completion, and recording after playback; Whim releases the audio
   session when playback ends. Simulator fixtures prove the UI/state only.
6. Verify VoiceOver focus/labels, large text, sufficient contrast in light/dark mode,
   Reduce Motion, haptic plus visible start/stop feedback, and destructive confirmation.
7. With a real configured webhook, capture and observe direct Sent while iPhone is
   disconnected. Remove/revoke configuration and confirm failures stay recoverable.

Configuration transfer and Last synchronized acceptance belong to Task 9. Until
synchronization exists, the Watch explicitly shows Last synchronized: unavailable.

## Launch distinction

Cold process/window launch starts capture after permission. A warm app-icon re-entry
uses the same scene activation signal as wrist-down and therefore restores existing
capture or leaves the app idle after Stop, Discard, or interruption. Use the visible
Record action to start another Recording Session. Explicit complication/intent/URL
capture entry points belong to Task 10; do not count warm icon re-entry as automatic
capture in this acceptance run.

## Record a Whim from the Ultra Action button

1. On a signed build installed on an Apple Watch Ultra, grant Whim microphone
   access and configure a test webhook and silence auto-stop. Create a shortcut
   with the native **Record a Whim** action, enable Show on Apple Watch, and assign
   it to the Action button.
2. Quit Whim and press the Action button from the watch face. Expect Whim to show
   one active Recording Session without an error. Speak, then stay quiet for the
   configured interval. Verify one playable Note and one webhook Delivery.
3. Repeat with Whim already open on a Note, then run the shortcut again
   while recording. Expect the recorder to stay visible and the elapsed timer to
   continue. Verify one additional Note and Delivery after silence.
4. Deny microphone access and run the shortcut again. Verify that Whim shows
   microphone guidance and leaves the recorder idle.
5. On watchOS 26 and later, restore microphone access and assign Whim's
   **Record a Whim** control under Action Button → Action → Control. Verify
   the Watch tile displays the compact Whim logo above **Record a Whim**. With
   the companion app installed, note whether **From your iPhone** also lists Whim;
   that control records on the iPhone. If
   the previous assignment used the mirrored iPhone control, select the Watch
   control again. Disconnect the iPhone and repeat steps 2 and 3 with this
   assignment. Expect capture to work on the Watch and the saved Note to follow
   the usual Delivery rules.

## Immediate discard

During capture, verify Discard is red with a minimum 100 × 44 point target. Tap beside the text within the button: capture ends immediately without confirmation, and recent Notes contains no new Note. Repeat with VoiceOver.

## Corner complication

Status: pending physical-device execution. On the 41 mm Infograph simulator,
using the compact symbol at 21 points with content curving enabled still produced
a blank idle icon while the native Record label remained visible. The deterministic
asset/size regression passed in that state, so it cannot validate WidgetKit's
private face renderer. After disabling idle content curving and installing the updated build, the
actual face displayed the complete small logo above the native Record label.
Recording and warning keep their original behavior. Physical Watch acceptance
and the remaining corner/tint/wrist-down checks below are still required.

Validation: the compact-logo raster regression failed against release 1.2.2
before the asset/size change, then all 22 Watch tests passed on the 41 mm
simulator. After the content-curving fix, `npm run test:all` passed with the
iPhone app-update flow and both Watch complication-launch UI cases selected.
The final Watch UI result reported two passes, no failures and no skipped tests.

Before checking the face, verify the installed app version and build on both
physical devices with `devicectl device info apps`. An iPhone installation does
not prove its Watch companion updated. During local acceptance, the iPhone had
build 28 while the Watch still had build 1; direct Watch installation brought
both devices to 1.2.2 (28). The user then confirmed the small logo appears on
the physical Watch. Remaining corner/tint/wrist-down checks are still pending.

1. Run on a 41 mm Watch and a larger Watch, recording each model and watchOS
   version. Edit an Infograph watch face and choose each of its four Corner slots in turn.
   Verify Whim → Record a Whim is available and can be added. Keep a Circular
   Whim complication on the same face to check existing support.
2. While idle, verify the Corner shows the complete compact Whim logo, with a
   native curved “Record” label and no circular background. Tap it with
   microphone access granted: expect immediate capture. Return to the face and
   verify the red recording glyph sits close to the curved elapsed-time label,
   with a tight clear gap and no overlap. The lifted label must stay fully
   visible in every corner. The timer remains on the bezel.
   The small logo must fit the available image canvas without cropping, becoming
   blank, or covering adjacent clock details. On the 41 mm model, verify that
   adding Whim from the picker produces a visible idle logo on the actual face,
   and that it remains visible after wrist-down and returning from the app.
   Keep the native Record label's font and placement. Repeat in all four corners;
   watchOS controls orientation. Stop and warning retain their existing sizes.
3. Tap the Corner during capture: expect the same Recording Session, not a
   second one. Stop in Whim and verify one playable Note and the idle mark.
4. Produce a failed Note. While idle, verify an angled white SF warning symbol with a black exclamation cutout and curved
   “Check Notes” label. While recording, verify the warning sits beside the
   curved elapsed time, clear of the red glyph. Repeat with a tinted face and
   Always On dimming; verify legibility and VoiceOver labels in all four Corners.
   VoiceOver must announce the actual elapsed duration as well as the recording
   label, including when failed Notes exist; refocus after a few seconds and
   verify the announced duration advances.
   The standalone warning should sit as close to its label as Stop does. Both
   the standalone warning glyph and the warning beside the timer must align
   with the text's local angle in each corner, without touching the label.

Evidence: Watch model/watchOS version, build, screenshots of the picker and
each Corner state, and the saved Note. Deterministic companion coverage checks
the compiled widget's family registration, layout fitting 20–38-point canvases,
the rendered compact asset, circular-mask clearance, and shared bezel gap for
Stop and warning. Installed-app complication launch coverage checks capture
and saving. Face layout and system picker installation
remain physical acceptance cases.

## Capture control bounds and history toolbar

On the normal capture screen, verify the touch target and VoiceOver focus cover
the full 72 point glass circle rather than only its center symbol. Tap between
the symbol and the circle's edge to Stop, then repeat to Record. Scroll to
Previous Notes and verify the first Note clears the native toolbar by at least
44 points, including with large text. The installed Watch UI cases cover the
control bounds, off-center taps, and toolbar clearance; physical VoiceOver
acceptance remains required.

## Double-tap recording control

On a Watch that supports the system Double Tap gesture, enable Double Tap in Settings
and grant Whim microphone access. With the capture screen visible and wrist raised:

1. Launch Whim and double-tap thumb and index finger while recording. Expect Stop
   to finalize one Note and show Record without scrolling to Previous Notes.
2. Double-tap again while idle. Expect a new Recording Session, elapsed time, and
   Stop without scrolling. Double-tap once more to save the second Note.
3. Scroll manually to Previous Notes and verify both Notes are present and playable.
4. Return to capture and repeat after wrist-down/wake. Verify the gesture stops the
   existing Recording Session and never triggers Discard.

Record device/watchOS version and a video showing the gesture and resulting state.
The installed-app companion test exercises repeated start/stop through the targeted
buttons and checks that two Notes are saved without leaving capture. Physical
acceptance verifies the gesture binding and recognition: watchOS 27 simulator
`XCUIDevice.perform(handGesture: .doubleTap)` did not activate even a minimal
primary-action Button during verification.

## Liquid Glass capture transition (OS 26 and later)

1. From idle, tap Record. Expect the capture glass to remain visually continuous as its symbol becomes Stop, while a red Discard glass pill emerges directly below it. It must not fade in as an unrelated control or merge with Settings.
2. Tap Discard once. Expect capture to end immediately and the pill to merge back into the capture control. Repeat rapidly, then Stop; no leftover or duplicate controls may intercept taps.
3. Enable Reduce Motion. Repeat: controls change without the morph animation. Enable Reduce Transparency: controls remain legible with opaque surfaces.
4. Verify the existing large hit targets and VoiceOver labels. On pre-26 systems, retain the existing material capture button and plain red Discard without morphing.
5. Record a slow-motion screen capture on physical OS 26 hardware for the visual transition; automated journeys cover the resulting state and operable controls.

## Capture-first launch and error presentation

Measure first capture-frame appearance and actual microphone onset separately on cold and warm launches, with empty and populated stores. First activation with granted permission must capture while old audio recovery/synchronization continues. Stop must respond before that work finishes. Returning after wrist-down or Stop must not start a second session.

Deny microphone permission and launch: verify the error container/action sits in the upper half and tapping the whole glass card opens device-specific guidance. Grant access in Watch Settings and return: the error clears, and Record starts explicitly after the initial activation. Verify glass, older-OS material fallback, Reduce Transparency, VoiceOver, and large text. The compact message must wrap at large text sizes. Tap near the card edge as well as its text: both trigger recovery. Verify VoiceOver announces the action and offers Dismiss error for auxiliary failures; a horizontal swipe dismisses those failures without triggering retry. Stop/Discard must remain accessible. Include storage-full guidance followed by Check again after freeing space. Check initial speech preservation and wrist-down continuity on hardware.

Compact errors: verify the glass card fits its message without an empty scrolling area or a separate action row. Tapping anywhere on the card runs its recovery action; repeated taps during work are disabled.

## Logo waveform

On a physical Watch with microphone access granted:

1. Stop any Recording Session. Expect the idle capture screen to show the Whim
   logo waveform — flat lead-in and lead-out, the logo curve and its floating
   dot — as a stroke heavy enough to read as the app mark, with no "whim"
   wordmark. It sits above the Record button with space on both sides, clear of
   the clock and the control. It must not animate.
2. Tap Record in a quiet room. Expect the mark to travel into a flat line rather
   than being swapped out, and to stay flat until somebody speaks nearby.
3. Speak at varying loudness. Expect a voice trace that rises and falls with
   volume, moves only vertically and holds still for steady input.
4. Stop and Discard. Each time, expect the line to travel back into the logo.
   Repeat with Reduce Motion: the states change without animation.

Closest deterministic coverage: WhimCore LiveWaveform tests cover the resting
logo, the silent flat line, the voice trace and the travel between them;
WatchModel integration tests cover loudness and tone propagation and their
reset between Recording Sessions.

## Microphone permission explanation

Status: pending physical-device execution.

With microphone permission undecided, launch Whim. Verify the capture screen
explains why access is required and presents a neutral Continue action. Tap
Continue and verify the watchOS system permission prompt appears. Repeat from
undecided permission with both grant and denial. Denial must leave recording
blocked with the existing Settings guidance; granting access must allow capture.
The installed Watch UI regression resets system microphone authorization and
checks the neutral action without the debug permission adapter.

## Silence auto-stop (issue #50)

Status: pending physical paired-device acceptance.

1. On iPhone, open Settings → Apple Watch. Verify Auto-stop after silence is on,
   the default duration is 3 seconds, the slider reaches 2 and 10 seconds in
   one-second steps, and VoiceOver announces the label and duration with units.
   Check large Dynamic Type and disabled-slider presentation. Save each change.
2. Start Watch capture from the app, complication, and App Shortcut. Wait silently
   before speaking: capture must remain active. Speak normally, pause less than the
   selected interval, resume, then remain quiet for the full interval. Verify one
   completed Note, normal stop feedback, and normal Delivery without tapping Stop.
3. Repeat at 2 and 10 seconds. Confirm settings received during capture apply only
   to the next Recording Session. Disable auto-stop and confirm silence requires
   manual Stop. Re-enable and verify the previous duration is preserved.
4. Repeat with quiet speech, in a quiet room, with road noise, and with wind. Verify
   no premature cutoff. Record the environment and observed delay; sustained noise
   may prevent the level meter from identifying silence. Tune the internal levels
   only with deterministic regression coverage for the changed policy.
5. Lower the wrist and let the screen sleep during speech and silence. Verify the
   service still finalizes safely and returns to idle. No Speech permission is needed.
6. Disconnect the phone after settings synchronize, restart Whim on Watch, and repeat.
   Verify the cached settings still apply. Change settings while disconnected, reconnect,
   and verify pending changes apply and acknowledgement updates the phone's status.
7. Exercise manual Stop, immediate Discard, an audio interruption, and route changes
   near the silence boundary. Expect at most one local Note and one logical Delivery;
   Discard winning before finalization must leave no Note. Partial audio remains
   recoverable on failure. Simultaneous cross-device Attempts retain the same Note ID.
8. With continuous audio and with no meaningful audio after launch, verify the
   existing five-minute warning and safe stop still work. Confirm iPhone capture is
   unaffected by Watch auto-stop settings.

Evidence: paired models/OS versions, selected duration, environment, observed stop
latency, resulting Note/Delivery state, accessibility result, and wrist-down result.

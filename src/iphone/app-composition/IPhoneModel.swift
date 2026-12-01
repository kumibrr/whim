import Foundation
import Observation
import WhimCore

@MainActor @Observable public final class IPhoneModel {
    public private(set) var isHistoryPresented = false {
        didSet {
            if !isHistoryPresented { historyOpenTask?.cancel(); historyOpenTask = nil }
        }
    }
    public var canBrowse: Bool { recording == nil && !isRecordingPending }
    public let appUpdate: AppUpdateModel
    public var offersAppUpdate: Bool {
        startupState != nil && onboardingCompleted && canBrowse && sceneIsActive
            && !isHistoryPresented && appUpdate.pendingUpdate != nil
    }
    public func openHistory() {
        guard canBrowse, !isHistoryPresented else { return }
        isHistoryPresented = true
        if !hasLoadedHistory || historyError != nil {
            historyOpenTask = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                await self.loadHistory(generation: self.refreshGeneration)
            }
        }
    }
    public func prepareForNavigation(requiresSettings: Bool = false) async -> Bool {
        navigationGeneration += 1
        cancelNavigationSettingsRefresh()
        let generation = navigationGeneration
        await stopInlinePlayback()
        func canOpen() -> Bool { canBrowse && generation == navigationGeneration && !Task.isCancelled }
        guard canOpen() else { return false }
        if startupState == nil { await refreshCapture() }
        if requiresSettings, canOpen() {
            if hasCurrentSettings {
                isRefreshingNavigationSettings = true
                navigationSettingsTask = Task { [weak self] in
                    guard let self, self.navigationGeneration == generation, !Task.isCancelled else { return }
                    await self.loadPreferences { self.navigationGeneration == generation }
                    if self.navigationGeneration == generation {
                        self.navigationSettingsTask = nil
                        self.isRefreshingNavigationSettings = false
                    }
                }
            } else {
                await loadPreferences(ifCurrent: canOpen)
            }
        }
        return canOpen() && (!requiresSettings || hasCurrentSettings)
    }
    private var hasCurrentSettings: Bool { settings != nil && settingsResetRevision == resetRevision }
    public func closeHistory() async {
        guard isHistoryPresented else { return }
        navigationGeneration += 1
        cancelNavigationSettingsRefresh()
        isHistoryPresented = false
        await stopInlinePlayback()
    }
    private func cancelNavigationSettingsRefresh() {
        navigationSettingsTask?.cancel()
        navigationSettingsTask = nil
        isRefreshingNavigationSettings = false
    }
    public private(set) var waveforms: [NoteID: AudioWaveform] = [:]
    @ObservationIgnored private var waveformLoads: Set<NoteID> = []
    @ObservationIgnored private var inlineTask: Task<Void, Never>?
    private var sceneIsActive = true
    @ObservationIgnored private var navigationGeneration = 0
    @ObservationIgnored private var navigationSettingsTask: Task<Void, Never>?
    @ObservationIgnored private var inlineGeneration = 0
    @ObservationIgnored private var inlineOpeningGeneration: Int?
    @ObservationIgnored private var inlineNoteID: NoteID?
    @ObservationIgnored private var inlineCommand: Task<Void, Never>?
    @ObservationIgnored private var inlineCleanup: Task<Void, Never>?

    public func makeNoteDetail(_ id: NoteID) -> NoteDetailModel {
        NoteDetailModel(client: client, noteID: id, preview: notes.first { $0.id == id }) { [weak self] in self?.waveforms[id] }
    }

    public func loadWaveform(_ id: NoteID) async {
        guard waveforms[id] == nil, !waveformLoads.contains(id),
              notes.contains(where: { $0.id == id && $0.hasLocalAudio }) else { return }
        waveformLoads.insert(id)
        defer { waveformLoads.remove(id) }
        let value = try? await client.waveform(noteID: id)
        guard !Task.isCancelled, notes.contains(where: { $0.id == id && $0.hasLocalAudio }) else { return }
        if waveforms.count >= 64, let key = waveforms.keys.first { waveforms[key] = nil }
        waveforms[id] = value ?? .unavailable
    }
    public func playInline(_ id: NoteID) async {
        guard isHistoryPresented, canBrowse,
              notes.contains(where: { $0.id == id && $0.hasLocalAudio }) else { return }
        if inlineOpeningGeneration == inlineGeneration { inlineCommand?.cancel() }
        let cleanup = inlineCleanup
        inlineGeneration += 1
        let generation = inlineGeneration
        inlineOpeningGeneration = generation
        inlineTask?.cancel(); inlineTask = nil
        inlineNoteID = id
        let task = Task { [weak self, client] in
            await cleanup?.value
            guard let self, self.inlineGeneration == generation, !Task.isCancelled else { return }
            do {
                let value = try await client.playNote(id)
                guard self.inlineGeneration == generation else { return }
                self.playback = value
                self.failedPlaybackNoteID = nil
                if self.error?.recovery.operation == .playback { self.error = nil }
                self.startInlinePolling()
            } catch {
                guard self.inlineGeneration == generation else { return }
                self.failedPlaybackNoteID = id
                self.error = IPhoneError(error, operation: .playback); self.playback = nil; self.inlineNoteID = nil
            }
        }
        inlineCommand = task
        await task.value
        if inlineOpeningGeneration == generation { inlineOpeningGeneration = nil }
    }
    public func setSceneActive(_ active: Bool) async {
        sceneIsActive = active
        inlineTask?.cancel(); inlineTask = nil
        if active {
            await refresh()
            await refreshInlinePlayback()
            startInlinePolling()
        }
    }
    private func startInlinePolling() {
        guard sceneIsActive, inlineNoteID != nil else { return }
        inlineTask?.cancel()
        inlineTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
                guard let self, self.sceneIsActive else { break }
                await self.refreshInlinePlayback()
                if self.inlineNoteID == nil { break }
            }
        }
    }
    public func refreshInlinePlayback() async {
        guard sceneIsActive, inlineOpeningGeneration != inlineGeneration, let id = inlineNoteID else { return }
        let generation = inlineGeneration
        let value = await client.playbackSnapshot()
        guard generation == inlineGeneration, sceneIsActive, isHistoryPresented, recording == nil,
              !Task.isCancelled else { return }
        if value?.noteID == id.rawValue.uuidString.lowercased(), value?.isPlaying == true {
            playback = value
        } else { playback = nil; inlineNoteID = nil }
    }
    /// History shows playback failures on the affected row instead of the error card.
    public func playbackFailure(for id: NoteID) -> String? {
        guard failedPlaybackNoteID == id, error?.recovery.operation == .playback else { return nil }
        return error?.recovery.message
    }
    private func clearPlaybackFailure() {
        failedPlaybackNoteID = nil
        if error?.recovery.operation == .playback { error = nil }
    }
    public func stopInlinePlayback() async {
        let needsStop = inlineNoteID != nil || playback?.isPlaying == true
        clearPlaybackFailure()
        inlineGeneration += 1
        inlineTask?.cancel(); inlineTask = nil
        inlineNoteID = nil; playback = nil
        let prior = inlineCommand
        guard needsStop else { await prior?.value; return }
        prior?.cancel()
        let cleanup = inlineCleanup
        let task = Task { [client] in
            await cleanup?.value
            await client.stopPlayback()
        }
        inlineCleanup = task
        inlineCommand = task
        await task.value
    }

    public let client: any WhimClient
    public private(set) var startupState: StartupProjection? { didSet { reconcileCollapsedFailures() } }
    public private(set) var historyError: IPhoneError? { didSet { reconcileCollapsedFailures() } }
    public private(set) var settingsError: IPhoneError? { didSet { reconcileCollapsedFailures() } }
    public private(set) var maintenanceError: IPhoneError? { didSet { reconcileCollapsedFailures() } }
    @ObservationIgnored private var maintenanceTask: Task<Void, Never>?
    private var failedPlaybackNoteID: NoteID?
    public var captureReady: Bool { !activeFailures.contains(where: \.blocksCapture) }
    @ObservationIgnored private var stoppingForFailure = false
    @ObservationIgnored private var captureFailureNotice: String?
    @ObservationIgnored private var captureFailureSessionID: String?
    public private(set) var isResolvingError = false
    @ObservationIgnored private var lastCaptureCommand = CaptureCommand.start
    private enum CaptureCommand { case start, stop, discard }
    // Keep resolved issues collapsed, but surface any newly appearing failure.
    private var collapsedFailures: [ActionableFailure] = []
    private var activeFailures: [ActionableFailure] {
        var failures: [ActionableFailure] = []
        if let value = error?.recovery, value.blocksCapture { failures.append(value) }
        if let microphone = startupState?.microphone, microphone == .denied || microphone == .restricted,
           !failures.contains(where: { $0.action == .microphoneSettings }) {
            failures.append(ActionableFailure(WhimServiceError.permissionDenied, operation: .capture))
        }
        if let value = error?.recovery, !value.blocksCapture { failures.append(value) }
        failures.append(contentsOf: [historyError, settingsError, maintenanceError].compactMap { $0?.recovery })
        return failures
    }
    public var failureCount: Int { activeFailures.count }
    public var areFailuresCollapsed: Bool { !collapsedFailures.isEmpty && collapsedFailures == activeFailures }
    public func collapseFailures() { collapsedFailures = activeFailures }
    public func expandFailures() { collapsedFailures = [] }
    private func reconcileCollapsedFailures() {
        guard !collapsedFailures.isEmpty else { return }
        let current = activeFailures
        collapsedFailures = current.allSatisfy { collapsedFailures.contains($0) } ? current : []
    }
    public var visibleFailure: ActionableFailure? { activeFailures.first }
    public func dismissAuxiliaryError() {
        if historyError != nil { historyError = nil } else if settingsError != nil { settingsError = nil } else { maintenanceError = nil }
    }
    public func retryVisibleFailure() async {
        guard !isResolvingError else { return }
        isResolvingError = true
        defer { isResolvingError = false }
        switch visibleFailure?.operation {
        case .history: await loadHistory(generation: refreshGeneration)
        case .settings: await loadPreferences(generation: refreshGeneration)
        case .request: error = nil; await refresh()
        case .playback:
            if let id = failedPlaybackNoteID { await playInline(id) }
        case .maintenance:
            maintenanceTask = nil
            startMaintenanceIfNeeded()
            await maintenanceTask?.value
        case .capture:
            switch lastCaptureCommand {
            case .start: await startRecording()
            case .stop: await stopRecording()
            case .discard: await discardRecording()
            }
        default:
            await refreshCapture()
            if captureReady { Task { await self.refresh() } }
        }
    }
    public var onboardingCompleted: Bool { startupState?.onboardingCompleted ?? onboardingHint }
    private let onboardingHint: Bool
    @ObservationIgnored private var captureRevision = 0
    @ObservationIgnored private var resetRevision = 0
    @ObservationIgnored private var settingsResetRevision = 0
    @ObservationIgnored private var nextSettingsRead = 0
    @ObservationIgnored private var appliedSettingsRead = 0
    @ObservationIgnored private var historyRevision = 0
    @ObservationIgnored private var followupRefresh: Task<Void, Never>?
    public private(set) var settings: SettingsProjection?
    private var isRefreshingNavigationSettings = false
    public var settingsForEditing: SettingsProjection? {
        hasCurrentSettings && !isRefreshingNavigationSettings ? settings : nil
    }
    public private(set) var recording: RecordingProjection?
    public private(set) var notes: [NoteProjection] = []
    private static let historyPreviewCount = 24
    @ObservationIgnored private var historyOpenTask: Task<Void, Never>?
    private var hasLoadedHistory = false
    public var isLoadingHistory: Bool { !hasLoadedHistory && historyError == nil }
    public private(set) var playback: PlaybackProjection?
    public private(set) var error: IPhoneError? { didSet { reconcileCollapsedFailures() } }
    public private(set) var isRefreshing = false
    public private(set) var isPending = false
    public private(set) var isRecordingPending = false
    public private(set) var elapsedSeconds = 0.0
    public private(set) var peakPowerDBFS = -160.0
    public private(set) var recordingTone = 0.0
    public private(set) var feedback = ""
    @ObservationIgnored private let permissionReviewDefaults: UserDefaults
    private static let permissionReviewKey = "permissions.pageVisited.v1"
    public private(set) var hasReviewedPermissions: Bool
    public var offersPermissionReview: Bool {
        guard !hasReviewedPermissions, recording == nil, let permissions = settings?.permissions else { return false }
        return [permissions.microphone, permissions.speech, permissions.notifications].contains { $0 != .granted }
    }
    public func markPermissionsReviewed() {
        hasReviewedPermissions = true
        permissionReviewDefaults.set(true, forKey: Self.permissionReviewKey)
    }
    public private(set) var revision = 0
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var lastSequence: UInt64 = 0
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var eventsDuringRefresh: [WhimEvent] = []
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshRequested = false
    @ObservationIgnored private var settingsRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var settingsRefreshRequested = false
    @ObservationIgnored private var completionGeneration = 0

    public init(client: any WhimClient, onboardingCompletedHint: Bool = false, permissionReviewDefaults: UserDefaults = .standard,
                appUpdateDefaults: UserDefaults = UserDefaults(suiteName: WhimProductionComposition.preferenceSuiteName) ?? .standard) {
        self.client = client; self.onboardingHint = onboardingCompletedHint
        self.appUpdate = AppUpdateModel(client: client, defaults: appUpdateDefaults)
        self.permissionReviewDefaults = permissionReviewDefaults
        self.hasReviewedPermissions = permissionReviewDefaults.bool(forKey: Self.permissionReviewKey)
    }
    deinit { observation?.cancel(); inlineTask?.cancel(); navigationSettingsTask?.cancel(); settingsRefreshTask?.cancel(); historyOpenTask?.cancel() }
    public func start() async {
        guard observation == nil else { return }
        lastSequence = 0
        let stream = client.events()
        observation = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled else { break }
                self?.receive(event)
            }
        }
        await refresh()
    }
    public func stop() {
        navigationGeneration += 1
        cancelNavigationSettingsRefresh()
        inlineGeneration += 1; inlineTask?.cancel(); inlineTask = nil
        inlineNoteID = nil
        let prior = inlineCommand
        Task { [client] in await prior?.value; await client.stopPlayback() }
        followupRefresh?.cancel(); followupRefresh = nil
        maintenanceTask?.cancel(); maintenanceTask = nil
        historyOpenTask?.cancel(); historyOpenTask = nil
        observation?.cancel(); observation = nil
        refreshTask?.cancel(); refreshTask = nil
        settingsRefreshTask?.cancel(); settingsRefreshTask = nil; settingsRefreshRequested = false
        refreshGeneration += 1; completionGeneration += 1
        isRefreshing = false; eventsDuringRefresh = []
    }
    public func refresh() async {
        refreshRequested = true
        if let refreshTask { await refreshTask.value; return }
        let task = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.refreshRequested = false
                await self.loadSnapshot()
            } while self.refreshRequested && !Task.isCancelled
        }
        refreshTask = task
        await task.value
        refreshTask = nil
    }
    public func refreshCapture() async {
        let revision = captureRevision
        let reset = resetRevision
        let generation = refreshGeneration
        do {
            let value = try await client.startup()
            guard generation == refreshGeneration, !Task.isCancelled else { return }
            if revision == captureRevision { recording = value.recording }
            startupState = StartupProjection(onboardingCompleted: reset == resetRevision ? value.onboardingCompleted : onboardingCompleted,
                microphone: value.microphone, recording: recording)
            appUpdate.prepare(onboardingCompleted: onboardingCompleted)
            if let settings {
                self.settings = SettingsProjection(preferences: settings.preferences, webhook: settings.webhook,
                    onboardingCompleted: onboardingCompleted, permissions: settings.permissions, watch: settings.watch)
            }
            if error?.recovery.operation == .preparation || error?.recovery.action == .microphoneSettings { error = nil }
            if let recording { elapsedSeconds = max(elapsedSeconds, Date().timeIntervalSince(recording.createdAt)) }
            if recording != nil || !onboardingCompleted { isHistoryPresented = false }
        } catch is CancellationError {} catch { self.error = IPhoneError(error, operation: .preparation) }
        await stopForBlockingFailure()
    }

    private func loadSnapshot() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        let playbackGeneration = inlineGeneration
        eventsDuringRefresh = []; isRefreshing = true
        defer { if generation == refreshGeneration { isRefreshing = false; eventsDuringRefresh = [] } }
        // History has its own storage preparation and can appear while capture status is pending.
        async let history: Void = loadHistory(generation: generation)
        await refreshCapture()
        guard generation == refreshGeneration, !Task.isCancelled else { return }
        startMaintenanceIfNeeded()
        async let preferences: Void = loadPreferences(generation: generation)
        let playing = await client.playbackSnapshot()
        if generation == refreshGeneration, playbackGeneration == inlineGeneration { playback = playing }
        _ = await (history, preferences)
        guard generation == refreshGeneration, !Task.isCancelled else { return }
        for event in eventsDuringRefresh { fold(event) }
        revision += 1
    }

    private func startMaintenanceIfNeeded() {
        guard maintenanceTask == nil else { return }
        maintenanceTask = Task { [weak self, client] in
            do {
                try await client.maintain()
                guard let self, !Task.isCancelled else { return }
                self.maintenanceError = nil
                await self.loadHistory(generation: self.refreshGeneration)
            } catch is CancellationError {
                // Delete cancels service maintenance, not this presentation task.
                guard let self, !Task.isCancelled else { return }
                self.maintenanceTask = nil
                self.startMaintenanceIfNeeded()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.maintenanceError = IPhoneError(error, operation: .maintenance)
                await self.stopForBlockingFailure()
                // Recovery may have made partial progress before an unrelated candidate failed.
                await self.loadHistory(generation: self.refreshGeneration)
            }
        }
    }

    private func loadHistory(generation: Int) async {
        let includeOlderNotes = isHistoryPresented
        let before = historyRevision
        do {
            if !includeOlderNotes || !hasLoadedHistory {
                let count = Self.historyPreviewCount
                let recent = try await client.recentNotes(limit: count + 1)
                guard generation == refreshGeneration, !Task.isCancelled else { return }
                guard before == historyRevision else { return await loadHistory(generation: generation) }
                if isHistoryPresented && hasLoadedHistory {
                    // A preview must not replace a complete snapshot in the open sheet.
                    if !includeOlderNotes { await loadHistory(generation: generation) }
                    return
                }
                let complete = recent.count <= count
                applyHistorySnapshot(complete ? recent : Array(recent.prefix(count)), complete: complete)
                if complete { return }
            }
            guard includeOlderNotes, isHistoryPresented else { return }
            let snapshot = try await client.listNotes(filter: .all)
            guard generation == refreshGeneration, isHistoryPresented, !Task.isCancelled else { return }
            // A Note event may have arrived while this snapshot was being read.
            guard before == historyRevision else { return await loadHistory(generation: generation) }
            applyHistorySnapshot(snapshot)
        } catch is CancellationError {} catch {
            guard generation == refreshGeneration, !Task.isCancelled else { return }
            historyError = IPhoneError(error, operation: .history)
            await stopForBlockingFailure()
        }
    }

    private func applyHistorySnapshot(_ snapshot: [NoteProjection], complete: Bool = true) {
        let ordered = snapshot.sorted(by: Self.notePrecedes)
        if notes != ordered { notes = ordered }
        hasLoadedHistory = complete
        historyError = nil
        if complete && !waveforms.isEmpty {
            let playable = Set(ordered.lazy.filter(\.hasLocalAudio).map(\.id))
            let retained = waveforms.filter { playable.contains($0.key) }
            if retained.count != waveforms.count { waveforms = retained }
        }
    }

    private func loadPreferences(generation: Int) async {
        await loadPreferences { generation == refreshGeneration }
    }

    private func loadPreferences(ifCurrent: () -> Bool) async {
        let reset = resetRevision
        nextSettingsRead += 1
        let read = nextSettingsRead
        func canApply() -> Bool {
            reset == resetRevision && read > appliedSettingsRead && ifCurrent() && !Task.isCancelled
        }
        do {
            let preferences = try await client.settings()
            guard canApply() else { return }
            appliedSettingsRead = read
            settingsResetRevision = reset
            settings = SettingsProjection(preferences: preferences.preferences, webhook: preferences.webhook,
                onboardingCompleted: onboardingCompleted, permissions: preferences.permissions, watch: preferences.watch)
            settingsError = nil
        } catch is CancellationError {} catch {
            guard canApply() else { return }
            if hasCurrentSettings { appliedSettingsRead = read }
            settingsError = IPhoneError(error, operation: .settings)
            await stopForBlockingFailure()
        }
    }
    public func perform(_ operation: () async throws -> Void) async {
        guard !isPending else { return }
        isPending = true; error = nil
        defer { isPending = false }
        do {
            try await operation()
            await refreshCapture()
            followupRefresh?.cancel()
            followupRefresh = Task { [weak self] in
                guard !Task.isCancelled else { return }
                await self?.refresh()
            }
        } catch is CancellationError {} catch { self.error = IPhoneError(error, operation: .request) }
    }
    public func startRecording() async {
        guard recording == nil else { return }
        captureFailureNotice = nil
        captureFailureSessionID = nil
        lastCaptureCommand = .start
        await capture {
            if inlineNoteID != nil || playback?.isPlaying == true {
                await stopInlinePlayback()
            } else {
                clearPlaybackFailure()
                await inlineCommand?.value
            }
            let revision = captureRevision
            let value = try await client.startRecording(source: .iphone)
            try await reconcileRecording(value, since: revision)
        }
    }
    public func stopRecording() async {
        lastCaptureCommand = .stop
        await capture {
            let revision = captureRevision
            let note = try await client.stopRecording()
            try await reconcileRecording(nil, since: revision)
            if let note {
                updateHistory(note)
                feedback = "Note saved"
            } else { feedback = "Short recording discarded" }
        }
    }
    public func discardRecording() async {
        lastCaptureCommand = .discard
        await capture {
            let revision = captureRevision
            try await client.discardRecording()
            try await reconcileRecording(nil, since: revision)
            feedback = "Recording discarded"
        }
    }
    private func capture(_ operation: () async throws -> Void) async {
        guard !isRecordingPending else { return }; isRecordingPending = true; error = nil
        do {
            try await operation()
        } catch is CancellationError {} catch { self.error = IPhoneError(error) }
        isRecordingPending = false
        await stopForBlockingFailure()
    }
    private func reconcileRecording(_ result: RecordingProjection?, since revision: Int) async throws {
        var value = result
        if revision != captureRevision {
            guard value != recording else { return }
            // Events may include this command or a newer Shortcut/reset. Read only
            // the active session; never join startup, history, or optional checks.
            let before = captureRevision
            value = try await client.activeRecording()
            guard before == captureRevision else { return }
        }
        if value?.sessionID != recording?.sessionID { elapsedSeconds = 0; peakPowerDBFS = -160; recordingTone = 0 }
        captureRevision += 1; recording = value
        if value != nil { isHistoryPresented = false }
    }
    /// Late checks may stop capture, but never discard the audio the user just recorded.
    private func stopForBlockingFailure() async {
        guard recording != nil, !isRecordingPending, !stoppingForFailure,
              let failure = activeFailures.first(where: \.blocksCapture) else { return }
        let sessionID = recording?.sessionID
        stoppingForFailure = true
        isRecordingPending = true
        defer {
            stoppingForFailure = false; isRecordingPending = false
            if let recording, recording.sessionID != sessionID {
                Task { await self.stopForBlockingFailure() }
            }
        }
        captureFailureSessionID = sessionID
        captureFailureNotice = "Recording stopped. " + failure.message
        do {
            let revision = captureRevision
            let note = try await client.stopRecording()
            try await reconcileRecording(nil, since: revision)
            if let note {
                updateHistory(note)
            }
            if captureFailureSessionID == sessionID {
                captureFailureNotice = "Recording stopped. " + (note == nil ? "No usable audio was saved. " : "Note saved. ") + failure.message
                feedback = captureFailureNotice ?? ""
            }
        } catch {
            // Finalization preserves recoverable audio on disk even if saving the Note fails.
            let failure = IPhoneError(error)
            self.error = failure
            let before = captureRevision
            do {
                let active = try await client.activeRecording()
                if before == captureRevision { captureRevision += 1; recording = active }
            } catch { /* Keep the last known state. */ }
            if captureFailureSessionID == sessionID {
                captureFailureNotice = (recording == nil ? "Recording stopped. " : "Recording could not stop. ") + failure.recovery.message
                feedback = captureFailureNotice ?? ""
            }
        }
    }
    private func receive(_ event: WhimEvent) {
        guard event.sequence > lastSequence else { return }
        let gap = event.sequence != lastSequence + 1
        lastSequence = event.sequence
        let previousSessionID = recording?.sessionID
        let finishingID = recording?.noteID
        if isRefreshing { eventsDuringRefresh.append(event) }
        fold(event)
        switch event.type {
        case .recordingStarted:
            if event.recording?.sessionID != captureFailureSessionID {
                captureFailureNotice = nil; captureFailureSessionID = nil
            }
            completionGeneration += 1
            if previousSessionID != event.recording?.sessionID {
                elapsedSeconds = 0; peakPowerDBFS = -160; recordingTone = 0
            }
            feedback = "Recording started"
        case .recordingStopped:
            // The event's durable Note confirms the save even if a local Stop
            // command already cleared the active recording before delivery.
            feedback = captureFailureNotice ?? (event.note == nil ? "Recording stopped" : "Note saved")
            completionGeneration += 1
            if event.note == nil, let finishingID, let uuid = UUID(uuidString: finishingID) {
                let generation = completionGeneration
                Task { [weak self, client] in
                    let saved = try? await client.note(id: NoteID(rawValue: uuid))
                    guard let self, generation == self.completionGeneration, saved != nil else { return }
                    self.feedback = self.captureFailureNotice ?? "Note saved"
                }
            }
        case .recordingDiscarded, .notesReset:
            completionGeneration += 1
            feedback = event.type == .notesReset ? "" : "Recording discarded"
        default: break
        }
        if gap || event.type == .notesReset || (event.type == .settingsChanged && startupState == nil) {
            Task { [weak self] in await self?.refresh() }
        } else if event.type == .settingsChanged {
            refreshSettingsFromEvent()
        }
    }

    private func refreshSettingsFromEvent() {
        settingsRefreshRequested = true
        guard settingsRefreshTask == nil else { return }
        settingsRefreshTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            repeat {
                self.settingsRefreshRequested = false
                await self.loadPreferences(generation: self.refreshGeneration)
            } while self.settingsRefreshRequested && !Task.isCancelled
            if !Task.isCancelled { self.settingsRefreshTask = nil }
        }
    }

    private func fold(_ event: WhimEvent) {
        if [.noteChanged, .noteDeleted, .notesReset].contains(event.type) { historyRevision += 1 }
        if [.recordingStarted, .recordingStopped, .recordingDiscarded, .notesReset].contains(event.type) {
            captureRevision += 1
        }
        switch event.type {
        case .noteChanged:
            if let note = event.note {
                updateHistory(note)
                if !note.hasLocalAudio { removeHistoryAudio(note.id) }
            }
        case .noteDeleted:
            if let rawID = event.noteID, let uuid = UUID(uuidString: rawID) {
                let id = NoteID(rawValue: uuid)
                if let index = notes.firstIndex(where: { $0.id == id }) { notes.remove(at: index) }
                removeHistoryAudio(id)
            }
        case .notesReset:
            maintenanceTask?.cancel(); maintenanceTask = nil; maintenanceError = nil
            appUpdate.prepare(onboardingCompleted: false)
            resetRevision += 1
            hasReviewedPermissions = false
            permissionReviewDefaults.removeObject(forKey: Self.permissionReviewKey)
            notes = []; waveforms = [:]; recording = nil; playback = nil; isHistoryPresented = false
            hasLoadedHistory = false
            startupState = StartupProjection(onboardingCompleted: false,
                microphone: startupState?.microphone ?? .notDetermined, recording: nil)
        case .recordingStarted: recording = event.recording; playback = nil; isHistoryPresented = false
        case .recordingStopped, .recordingDiscarded: recording = nil
        case .recordingProgress:
            if let elapsed = event.elapsedSeconds { elapsedSeconds = elapsed }
            if let power = event.peakPowerDBFS { peakPowerDBFS = Double(power) }
            if let tone = event.recordingTone, tone.isFinite {
                let bounded = max(0, min(1, Double(tone)))
                if abs(bounded - recordingTone) >= 0.015 { recordingTone = bounded }
            }
        default: break
        }
        if event.type == .recordingStarted || event.type == .notesReset {
            clearPlaybackFailure()
            navigationGeneration += 1
            cancelNavigationSettingsRefresh()
            inlineGeneration += 1; inlineTask?.cancel(); inlineTask = nil; inlineNoteID = nil
        }
        if event.type != .recordingProgress { revision += 1 }
    }

    private func removeHistoryAudio(_ id: NoteID) {
        if failedPlaybackNoteID == id { clearPlaybackFailure() }
        if waveforms[id] != nil { waveforms.removeValue(forKey: id) }
        if inlineNoteID == id {
            Task { if inlineNoteID == id { await stopInlinePlayback() } }
        }
    }

    private func updateHistory(_ note: NoteProjection) {
        if let index = notes.firstIndex(where: { $0.id == note.id }) {
            guard notes[index] != note else { return }
            if notes[index].createdAt == note.createdAt {
                notes[index] = note
                return
            }
            notes.remove(at: index)
        }
        let index = notes.firstIndex { Self.notePrecedes(note, $0) } ?? notes.endIndex
        notes.insert(note, at: index)
    }

    private nonisolated static func notePrecedes(_ lhs: NoteProjection, _ rhs: NoteProjection) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
        return lhs.id.rawValue.uuidString < rhs.id.rawValue.uuidString
    }
}

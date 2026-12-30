import Foundation
import Observation
import WhimCore

@MainActor @Observable public final class NoteDetailModel {
    public private(set) var note: NoteDetailProjection?
    public private(set) var preview: NoteProjection?
    public private(set) var waveform: AudioWaveform?
    public private(set) var playback: PlaybackProjection?
    public private(set) var isPlaying = false
    public private(set) var isPending = false
    public private(set) var error: IPhoneError?
    public private(set) var deleted = false
    /// Nil while no playable audio is on this iPhone.
    public var sharedAudio: SharedAudio? {
        guard let note, note.hasLocalAudio else { return nil }
        return SharedAudio(note: note, noteID: noteID, client: client)
    }
    private let client: any WhimClient
    private let noteID: NoteID
    private let cachedWaveform: @MainActor () -> AudioWaveform?
    private var generation = 0
    private var playbackGeneration = 0
    private var playbackCommandGeneration = 0
    private var loadingWaveform = false
    private var audioGeneration = 0
    public init(client: any WhimClient, noteID: NoteID, preview: NoteProjection? = nil,
                cachedWaveform: @escaping @MainActor () -> AudioWaveform? = { nil }) {
        self.client = client; self.noteID = noteID; self.preview = preview; self.cachedWaveform = cachedWaveform
    }
    public func observe() async {
        let events = client.events()
        _ = await refreshNote()
        async let openingPlayback: Void = reconcilePlayback()
        var lastSequence: UInt64?
        for await event in events {
            guard !Task.isCancelled else { return }
            if let lastSequence, event.sequence <= lastSequence { continue }
            let gap = lastSequence.map { event.sequence - $0 > 1 } ?? false
            lastSequence = event.sequence
            if gap || event.type == .notesReset ||
                (event.type == .noteChanged && event.note?.id == noteID) ||
                (event.type == .noteDeleted && event.noteID.flatMap(UUID.init(uuidString:)) == noteID.rawValue) {
                _ = await refreshNote()
            }
        }
        if !Task.isCancelled { await openingPlayback }
    }
    public func refreshPlayback() async {
        guard isPlaying else { return }
        await reconcilePlayback()
    }
    private func reconcilePlayback() async {
        guard note?.hasLocalAudio == true, !Task.isCancelled else { return }
        playbackGeneration += 1
        let token = playbackGeneration
        let playing = await client.playbackSnapshot()
        guard token == playbackGeneration, !Task.isCancelled else { return }
        updatePlayback(playing)
    }
    public func refresh() async {
        if await refreshNote() { await reconcilePlayback() }
    }
    private func refreshNote() async -> Bool {
        generation += 1
        let token = generation
        do {
            let value = try await client.note(id: noteID)
            guard token == generation, !Task.isCancelled else { return false }
            if note != value { note = value }
            if preview != nil { preview = nil }
            guard value?.hasLocalAudio == true else {
                waveform = nil
                audioGeneration += 1
                playbackGeneration += 1
                updatePlayback(nil)
                return false
            }
            if waveform == nil, let cached = cachedWaveform(), case .samples = cached { waveform = cached }
            return true
        } catch is CancellationError {} catch {
            if token == generation, !Task.isCancelled {
                if preview != nil { preview = nil }
                self.error = IPhoneError(error)
            }
        }
        return false
    }
    private func updatePlayback(_ snapshot: PlaybackProjection?) {
        let value = note?.hasLocalAudio == true && snapshot?.noteID == noteID.rawValue.uuidString.lowercased() ? snapshot : nil
        if playback != value { playback = value }
        let playing = value?.isPlaying == true
        if isPlaying != playing { isPlaying = playing }
    }
    public func loadWaveform() async {
        guard note?.hasLocalAudio == true, waveform == nil, !loadingWaveform else { return }
        loadingWaveform = true
        let token = audioGeneration
        defer { loadingWaveform = false }
        let value = try? await client.waveform(noteID: noteID)
        guard !Task.isCancelled, audioGeneration == token, note?.hasLocalAudio == true else { return }
        waveform = value ?? .unavailable
    }
    public func play() async {
        await perform(context: .playback, refreshNote: false) {
            let command = playbackCommandGeneration
            let playing = try await client.playNote(noteID)
            guard command == playbackCommandGeneration, !Task.isCancelled else { return }
            playbackGeneration += 1
            updatePlayback(playing)
        }
    }
    public func stopPlayback() async {
        playbackCommandGeneration += 1
        playbackGeneration += 1
        updatePlayback(nil)
        await client.stopPlayback()
        playbackGeneration += 1
        updatePlayback(nil)
    }
    public func retry() async { await perform { try await client.retry(noteID: noteID) } }
    public func sendRecovered() async { await perform { try await client.sendRecovered(noteID: noteID) } }
    public func delete() async { await perform { try await client.delete(noteID: noteID); deleted = true } }
    private func perform(context: ActionableFailure.Operation = .request, refreshNote: Bool = true,
                         _ operation: () async throws -> Void) async {
        guard !isPending else { return }; isPending = true; error = nil
        defer { isPending = false }
        do {
            try await operation()
            if refreshNote { await refresh() }
        }
        catch is CancellationError {} catch { self.error = IPhoneError(error, operation: context) }
    }
}

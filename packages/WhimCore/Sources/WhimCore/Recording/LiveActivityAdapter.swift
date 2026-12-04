import Foundation

public enum RecordingActivityError: Error, Sendable { case unavailable }

public protocol RecordingActivitySystem: Sendable {
    func sessions() async -> [RecordingSessionID]
    func request(_ recording: RecordingSnapshot) async throws
    func update(sessionID: RecordingSessionID, signal: RecordingSignal) async
    func end(_ sessionID: RecordingSessionID) async
}

public actor LiveActivityAdapter: RecordingActivityManaging {
    private let system: any RecordingActivitySystem
    private let clock: any Clock
    private var lastPublication: [RecordingSessionID: (date: Date, signal: RecordingSignal)] = [:]
    private var endings: [RecordingSessionID: Task<Void, Never>] = [:]
    public init(system: any RecordingActivitySystem, clock: any Clock = SystemClock()) {
        self.system = system
        self.clock = clock
    }
    public func start(_ recording: RecordingSnapshot) async throws {
        let sessions = await system.sessions()
        let staleEndings = sessions.filter { $0 != recording.sessionID }.map(beginEnding)
        guard !sessions.contains(recording.sessionID) else { return }
        do {
            try await system.request(recording)
        } catch {
            guard !staleEndings.isEmpty else { throw error }
            // An old activity can occupy a system slot needed by this request.
            for ending in staleEndings { await ending.value }
            try await system.request(recording)
        }
    }
    public func update(sessionID: RecordingSessionID, signal: RecordingSignal) async {
        guard await system.sessions().contains(sessionID), endings[sessionID] == nil else { return }
        let now = clock.now
        if let last = lastPublication[sessionID],
           last.signal == signal || now.timeIntervalSince(last.date) < 0.2 { return }
        lastPublication[sessionID] = (now, signal)
        await system.update(sessionID: sessionID, signal: signal)
    }
    public func end(sessionID: RecordingSessionID) async {
        await beginEnding(sessionID).value
    }
    public func scheduleEnd(sessionID: RecordingSessionID) {
        _ = beginEnding(sessionID)
    }
    func beginStartupCleanup() async {
        for session in await system.sessions() { _ = beginEnding(session) }
    }
    public func reconcile(activeSessionID: RecordingSessionID?) async {
        for session in await system.sessions() where session != activeSessionID { await end(sessionID: session) }
    }

    private func beginEnding(_ sessionID: RecordingSessionID) -> Task<Void, Never> {
        if let ending = endings[sessionID] { return ending }
        lastPublication[sessionID] = nil
        let ending = Task {
            await system.end(sessionID)
            endings[sessionID] = nil
        }
        endings[sessionID] = ending
        return ending
    }
}

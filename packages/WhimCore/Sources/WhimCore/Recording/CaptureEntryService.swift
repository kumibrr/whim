import Foundation

public enum CaptureEntryResult: Equatable, Sendable {
    case recording(RecordingProjection)
    case openAppForMicrophonePermission
}

public struct CaptureEntryService: Sendable {
    private let client: any WhimClient
    private let source: CaptureSource
    public init(client: any WhimClient, source: CaptureSource) {
        self.client = client; self.source = source
    }
    public func record() async throws -> CaptureEntryResult {
        do { return .recording(try await client.startRecording(source: source)) }
        catch WhimServiceError.permissionDenied { return .openAppForMicrophonePermission }
    }
    public func stop() async throws -> NoteProjection? {
        try await Self.stop(client) { try await client.stopRecording() }
    }

    /// For App Intents. iOS ends the app if an `AudioRecordingIntent` returns while the audio session
    /// is active and its Live Activity is gone, so the intent has to outlast the end sound.
    public static func stop(_ client: any WhimClient,
                            _ stopRecording: @Sendable () async throws -> NoteProjection?) async throws -> NoteProjection? {
        do {
            let note = try await stopRecording()
            await client.waitUntilAudioSessionIsReleased()
            return note
        } catch {
            await client.waitUntilAudioSessionIsReleased()
            throw error
        }
    }
}

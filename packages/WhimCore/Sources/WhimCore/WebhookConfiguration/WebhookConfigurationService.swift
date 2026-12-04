import Foundation

public struct ConfigurationSaveCounts: Equatable, Sendable {
    public let unsent: Int
    public let failed: Int
    public let awaitingSetup: Int

    public init(unsent: Int, failed: Int, awaitingSetup: Int) {
        self.unsent = unsent
        self.failed = failed
        self.awaitingSetup = awaitingSetup
    }
}

public enum WebhookConfigurationSaveError: Error, CustomStringConvertible {
    case invalid([WebhookValidationError])

    public var description: String { "The webhook configuration is invalid." }
}

public struct WebhookConfigurationService: Sendable {
    private let store: any WhimStore
    private let credentialStore: any CredentialStore

    public init(store: any WhimStore, credentials: any CredentialStore) {
        self.store = store
        self.credentialStore = credentials
    }

    public func save(_ input: WebhookConfigurationInput, now: Date = Date()) async throws -> ConfigurationSaveCounts {
        try await saveTrackingSetupChanges(input, now: now).counts
    }

    func saveTrackingSetupChanges(_ input: WebhookConfigurationInput, now: Date = Date()) async throws
        -> (counts: ConfigurationSaveCounts, awaitingSetup: Set<NoteID>) {
        let validation = WebhookValidator.validate(input, now: now)
        guard let validated = validation.value else { throw WebhookConfigurationSaveError.invalid(validation.errors) }
        let unsent = try await store.unsentNoteProjections()
        let awaitingSetup = Set(unsent.lazy.filter { $0.status == .setupRequired }.map(\.id))
        let result = ConfigurationSaveCounts(unsent: unsent.count,
            failed: unsent.count { $0.status == .failed },
            awaitingSetup: awaitingSetup.count)
        try await credentialStore.save(validated.credentials, for: validated.revision.id)
        do {
            try await store.saveConfigurationRevision(validated.revision)
        } catch {
            try? await credentialStore.remove(for: validated.revision.id)
            throw error
        }
        return (result, awaitingSetup)
    }
}

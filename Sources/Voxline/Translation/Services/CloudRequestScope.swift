import Foundation

/// Inherited by the queue's child tasks. Nothing is shared across runs or with the settings UI.
@MainActor
public final class CloudRequestScope {
    @TaskLocal public static var current: CloudRequestScope?
    public init() {}

    private struct Credential: Hashable {
        let revision: UUID
        let serviceID: UUID
    }
    private var reads: [Credential: Task<String?, Error>] = [:]
    private var cooldowns: [UUID: ContinuousClock.Instant] = [:]

    static func read(_ vault: any TranslationCredentialVault, serviceID: UUID, revision: UUID) async throws -> String? {
        guard let current else { return try await vault.read(serviceID: serviceID) }
        let key = Credential(revision: revision, serviceID: serviceID)
        if let read = current.reads[key] { return try await read.value }
        let read = Task { try await vault.read(serviceID: serviceID) }
        current.reads[key] = read
        do { return try await read.value }
        catch {
            current.reads[key] = nil
            throw error
        }
    }

    func throttle(_ id: UUID, seconds: TimeInterval) {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        cooldowns[id] = max(cooldowns[id] ?? deadline, deadline)
    }

    func waitForCapacity(_ id: UUID) async throws {
        while let deadline = cooldowns[id], deadline > .now {
            try await Task.sleep(until: deadline, clock: .continuous)
        }
        try Task.checkCancellation()
    }
}

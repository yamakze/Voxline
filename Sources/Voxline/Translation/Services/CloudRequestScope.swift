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
    private var recoverySuccesses: [UUID: Int] = [:]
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
        recoverySuccesses[id] = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        cooldowns[id] = max(cooldowns[id] ?? deadline, deadline)
    }

    // After a throttle, reopen one slot per four successful uploads, within the provider ceiling.
    public func uploadLimit(for id: UUID, maximum: Int) -> Int {
        guard let count = recoverySuccesses[id] else { return maximum }
        return min(maximum, 1 + count / 4)
    }

    func uploaded(_ id: UUID) {
        guard let deadline = cooldowns[id], deadline <= .now else { return }
        recoverySuccesses[id, default: 0] += 1
    }

    func waitForCapacity(_ id: UUID) async throws {
        while let deadline = cooldowns[id], deadline > .now {
            try await Task.sleep(until: deadline, clock: .continuous)
        }
        try Task.checkCancellation()
    }
}

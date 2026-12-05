import Foundation

enum DelegationIsolation: String, Codable, Sendable {
    case shared, worktree
}

enum DelegationRuntimeMode: String, Codable, Sendable {
    case approvalRequired = "approval-required"
    case autoAcceptEdits = "auto-accept-edits"
    case auto
    case fullAccess = "full-access"
}

enum DelegationInteractionMode: String, Codable, Sendable {
    case `default`, plan
}

enum DelegatedTaskStatus: String, Codable, Sendable {
    case queued, starting, running, waiting, completed, failed, cancelled, interrupted

    var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled, .interrupted: true
        case .queued, .starting, .running, .waiting: false
        }
    }
}

struct RemoteDelegationAddress: Codable, Equatable, Sendable {
    let environmentId: String
    let taskId: UUID
}

struct RemoteDelegationStart: Codable, Equatable {
    let address: RemoteDelegationAddress
    let projectId: String?
    let repository: String?
    let providerInstanceId: String
    let model: String
    let options: [String: ModelOptionValue]?
    let task: String
    let title: String
    let role: String?
    let isolation: DelegationIsolation
    let runtimeMode: DelegationRuntimeMode
    let interactionMode: DelegationInteractionMode
    var inheritsRuntimeMode: Bool? = nil
    /// The child's driver as orchestrator_capabilities named it, such as `codex` or `claudeAgent`.
    var driverKind: String? = nil
    /// The thread that delegated the task. Older peers leave it out.
    var delegatedFrom: RemoteDelegationParent? = nil
}

/// T3 Code's `delegatedFrom`, without the environment: the receiving peer takes that from the authenticated link.
struct RemoteDelegationParent: Codable, Equatable, Sendable {
    let threadId: String
    let title: String
}

struct RemoteDelegationChild: Codable, Equatable, Sendable {
    let environmentId: String
    let threadId: String
    let label: String
    let link: String?
}

struct RemoteDelegationSnapshot: Codable, Equatable, Sendable {
    let taskId: UUID
    let status: DelegatedTaskStatus
    var child: RemoteDelegationChild?
    var runId: String?
    var providerInstanceId: String?
    var model: String?
    var executedModel: String?
    var summary: String?
    var hasPendingQuestion = false
    var pendingApproval: DelegationPendingApproval?
    /// The child's driver, for its provider logo. Older peers and T3 Code's thread reads leave it out.
    var driverKind: String?
}

struct DelegationPendingApproval: Codable, Equatable, Sendable {
    let requestId: String
    let kind: String
    let runId: String
}

struct DelegationCapabilities: Codable {
    struct Model: Codable {
        let id: String
        let label: String
        let options: [ModelOptionDescriptor]
    }

    struct ProviderInstance: Codable {
        let providerInstanceId: String
        let driverKind: String
        let label: String
        let models: [Model]
        let runtimeModes: [DelegationRuntimeMode]
        let interactionModes: [DelegationInteractionMode]
        var omittedModels: Int? = nil
    }

    let providers: [ProviderInstance]
    let isolationModes: [DelegationIsolation]
}

/// The peer definitively rejected the request. Connection failures use their own errors and can be retried.
struct RemoteDelegationRejected: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct DelegationEnvironment: Encodable {
    let environmentId: String
    let label: String
}

@MainActor
protocol RemoteDelegationClient {
    func environments() throws -> [DelegationEnvironment]
    /// Repeating the same start request for an address returns its existing task.
    func start(_ request: RemoteDelegationStart) async throws -> RemoteDelegationSnapshot
    func status(_ address: RemoteDelegationAddress) async throws -> RemoteDelegationSnapshot
    func cancel(_ address: RemoteDelegationAddress, reason: String?) async throws -> RemoteDelegationSnapshot
    func capabilities(environmentId: String, search: String?) async throws -> DelegationCapabilities
    /// Where a thread on a linked environment opens, or nil once it was deleted there.
    func threadLink(environmentId: String, threadId: String) async throws -> URL?
}

extension RemoteDelegationClient {
    func environments() throws -> [DelegationEnvironment] { [] }

    func capabilities(environmentId: String, search: String?) async throws -> DelegationCapabilities {
        throw RemoteDelegationRejected(message: "The linked environment does not publish delegation capabilities.")
    }

    func threadLink(environmentId: String, threadId: String) async throws -> URL? {
        throw RemoteDelegationRejected(message: "The linked environment does not open its threads here.")
    }
}

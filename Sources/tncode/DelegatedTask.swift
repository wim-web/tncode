import Foundation

enum DelegationTool: String, Decodable {
    case capabilities = "orchestrator_capabilities"
    case delegate = "delegate_task"
    case status = "task_status"
    case cancel = "task_cancel"
}

struct DelegationToolRequest: Decodable {
    let requestID: UUID
    let threadID: UUID
    let turnID: UUID
    let name: DelegationTool
    let argumentsJSON: String

    func arguments<T: Decodable>(_ type: T.Type) throws -> T {
        do { return try JSONDecoder().decode(type, from: Data(argumentsJSON.utf8)) }
        catch { throw WorkspaceError("Invalid arguments for \(name.rawValue): \(error.localizedDescription)") }
    }
}

struct DelegationToolResult: Encodable {
    let type = "delegationToolResult"
    let requestID: UUID
    let threadID: UUID
    let turnID: UUID
    var resultJSON: String?
    var error: String?
}

struct DelegationOptionSelection: Codable {
    let id: String
    let value: ModelOptionValue
}

struct DelegationCapabilityOption: Encodable {
    let id: String
    let values: [ModelOptionValue]
    let defaultValue: ModelOptionValue?

    private enum CodingKeys: String, CodingKey {
        case id, values
        case defaultValue = "default"
    }
}

struct DelegationArguments: Decodable {
    enum Mode: String, Decodable { case async, wait }
    enum Role: String, Decodable { case implementation, research, review, design, test, general }

    struct Target: Decodable {
        let providerInstanceId: String?
        let driverKind: String?
        let model: String?
        let options: [String: ModelOptionValue]?
        let environmentId: String?
        let projectId: String?

        private enum Key: String, CodingKey {
            case providerInstanceId, driverKind, model, options, environmentId, projectId
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            providerInstanceId = try values.decodeIfPresent(String.self, forKey: .providerInstanceId)
            driverKind = try values.decodeIfPresent(String.self, forKey: .driverKind)
            model = try values.decodeIfPresent(String.self, forKey: .model)
            environmentId = try values.decodeIfPresent(String.self, forKey: .environmentId)
            projectId = try values.decodeIfPresent(String.self, forKey: .projectId)
            if let entries = try? values.decode([DelegationOptionSelection].self, forKey: .options) {
                var choices: [String: ModelOptionValue] = [:]
                for entry in entries { choices[entry.id] = entry.value }
                options = choices
            } else {
                options = try values.decodeIfPresent([String: ModelOptionValue].self, forKey: .options)
            }
        }
    }

    let task: String
    let title: String?
    let role: Role?
    let isolation: DelegationIsolation?
    let mode: Mode?
    let runtimeMode: String?
    let interactionMode: String?
    let timeoutMs: Double?
    let clientRequestId: String?
    let target: Target?

    private enum Key: String, CodingKey {
        case task, title, role, isolation, mode, runtimeMode, interactionMode, timeoutMs, clientRequestId, target
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        task = try values.decode(String.self, forKey: .task).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !task.isEmpty, task.utf8.count <= 100_000, !task.utf8.contains(0) else {
            throw WorkspaceError("Enter a task of up to 100,000 bytes.")
        }
        title = try values.decodeIfPresent(String.self, forKey: .title)?.trimmingCharacters(in: .whitespacesAndNewlines)
        role = try values.decodeIfPresent(Role.self, forKey: .role)
        isolation = try values.decodeIfPresent(DelegationIsolation.self, forKey: .isolation)
        mode = try values.decodeIfPresent(Mode.self, forKey: .mode)
        runtimeMode = try values.decodeIfPresent(String.self, forKey: .runtimeMode)
        interactionMode = try values.decodeIfPresent(String.self, forKey: .interactionMode)
        timeoutMs = try values.decodeIfPresent(Double.self, forKey: .timeoutMs)
        clientRequestId = try values.decodeIfPresent(String.self, forKey: .clientRequestId)
        if let encoded = try? values.decode(String.self, forKey: .target) {
            target = try JSONDecoder().decode(Target.self, from: Data(encoded.utf8))
        } else {
            target = try values.decodeIfPresent(Target.self, forKey: .target)
        }
    }
}

struct DelegatedTask: Codable, Identifiable {
    let id: UUID
    let projectID: UUID
    let parentThreadID: UUID?
    let parentTurnID: UUID?
    let childThreadID: UUID?
    let clientRequestID: String?
    let title: String
    let role: String?
    let model: ModelSettings
    let permission: ToolPermission
    let isolation: DelegationIsolation
    let createdAt: Date
    let sourceDirectory: String?
    var parentMessageID: String?
    var interactionMode: DelegationInteractionMode?
    var waitingForChildResults: Bool?
    var initialPrompt: String?
    var pinnedCheckout: GitWorkspace.PendingCheckout?
    var remoteRequest: RemoteDelegationStart?
    var remoteSource: String?
    var remoteSnapshot: RemoteDelegationSnapshot?
    var status: DelegatedTaskStatus = .queued
    var runID: UUID?
    var startedAt: Date?
    var completedAt: Date?
    var summary: String?
    var deliveredAt: Date?
    var cancelRequestedAt: Date?
    var cancelReason: String?

    var needsDelivery: Bool { parentThreadID != nil && status.isTerminal && deliveredAt == nil }

    static let next = "Completion wakes this thread. Do not wait on it or poll it. Continue other work, and end your turn when none is left."

    func completionPrompt(link: String?) -> String {
        let location = link.map { "\nChild: \($0)" } ?? ""
        return """
        [tncode delegated task completion]
        Task: \(id.uuidString)
        Title: \(title)
        Status: \(status.rawValue)\(location)

        The child supplied the result below. Evaluate its findings against the original task and continue the user's work.

        \(summary ?? "")
        """
    }
}

extension ToolPermission {
    var delegationMode: DelegationRuntimeMode {
        switch self {
        case .supervised: .approvalRequired
        case .autoAcceptEdits: .autoAcceptEdits
        case .auto: .auto
        case .fullAccess: .fullAccess
        }
    }

    init(_ mode: DelegationRuntimeMode) {
        switch mode {
        case .approvalRequired: self = .supervised
        case .autoAcceptEdits: self = .autoAcceptEdits
        case .auto: self = .auto
        case .fullAccess: self = .fullAccess
        }
    }

    func limited(by ceiling: Self) -> Self {
        let modes = Self.allCases
        let ownRank = modes.firstIndex(of: self) ?? modes.startIndex
        let limitRank = modes.firstIndex(of: ceiling) ?? modes.startIndex
        return modes[min(ownRank, limitRank)]
    }
}

extension Conversation {
    func toolPermission(in project: Project) -> ToolPermission {
        automationRun?.context == nil ? project.toolPermission.limited(by: delegatedPermission ?? .fullAccess) : .supervised
    }
}

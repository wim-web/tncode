import Darwin
import Foundation

@MainActor
final class LinkedDelegationClient: RemoteDelegationClient {
    private let root: URL
    private let http: LinkedEnvironmentHTTP
    private let readCredential: (String) throws -> String?
    private let receipts: Receipts

    init(root: URL, http: LinkedEnvironmentHTTP = LinkedEnvironmentHTTP(),
         readCredential: ((String) throws -> String?)? = nil) {
        self.root = root
        self.http = http
        self.readCredential = readCredential ?? linkedEnvironmentVault.read
        receipts = Receipts(directory: root.appendingPathComponent("remote-delegation", isDirectory: true))
    }

    func configuredEnvironments() throws -> [LinkedEnvironmentConfiguration] {
        try LinkedEnvironmentConfiguration.load(from: root)
    }

    func capabilities(environmentId: String, search: String? = nil) async throws -> DelegationCapabilities {
        let (environment, credential) = try target(environmentId)
        let connection = try await http.connect(environment: environment, credential: credential,
                                                mode: environment.maximumRuntimeMode, interaction: .default)
        defer { Task { await http.close(connection) } }
        let capabilities: PeerCapabilities = try await http.call("orchestrator_capabilities", CapabilityQuery(search: search), on: connection)
        let runtimeModes: [DelegationRuntimeMode] = [.approvalRequired, .autoAcceptEdits, .auto, .fullAccess]
        let providers = capabilities.providers.filter(\.canRunChildTask).map { provider in
            let openCode = provider.driverKind == Provider.opencode.rawValue || provider.providerInstanceId == Provider.opencode.rawValue
            return DelegationCapabilities.ProviderInstance(providerInstanceId: provider.providerInstanceId,
                driverKind: provider.driverKind, label: provider.displayName ?? provider.providerInstanceId,
                models: provider.models.map { model in
                    .init(id: model.id, label: model.label ?? model.id, options: model.options?.map(\.descriptor) ?? [])
                },
                runtimeModes: (provider.runtimeModes ?? runtimeModes).filter {
                    $0.linkRank <= min(environment.maximumRuntimeMode.linkRank, capabilities.runtimeMode.linkRank)
                        && (!openCode || $0 != .auto)
                },
                interactionModes: capabilities.interactionMode == .plan ? [.plan] : [.default, .plan],
                omittedModels: provider.omittedModels)
        }
        var isolationModes: [DelegationIsolation] = []
        if environment.projects.contains(where: \.allowSharedCheckout) { isolationModes.append(.shared) }
        if environment.projects.contains(where: { $0.worktree != nil }) { isolationModes.append(.worktree) }
        return DelegationCapabilities(providers: providers, isolationModes: isolationModes)
    }

    func environments() throws -> [DelegationEnvironment] {
        try configuredEnvironments().map { .init(environmentId: $0.environmentId, label: $0.label) }
    }

    func threadLink(environmentId: String, threadId: String) async throws -> URL? {
        let (environment, credential) = try target(environmentId)
        let connection = try await http.connect(environment: environment, credential: credential,
                                                mode: environment.maximumRuntimeMode, interaction: .default)
        defer { Task { await http.close(connection) } }
        do {
            let read: ThreadPresence = try await http.call("t3_thread_read", ReadQuery(threadId: threadId), on: connection)
            guard read.thread.threadId == threadId else { throw LinkedDelegationError.unexpectedResponse }
        } catch LinkedDelegationError.threadNotFound {
            return nil
        }
        return Self.threadURL(environment, threadId: threadId)
    }

    private static func threadURL(_ environment: LinkedEnvironmentConfiguration, threadId: String) -> URL {
        environment.originURL.appending(component: "threads").appending(component: environment.environmentId)
            .appending(component: threadId)
    }

    func start(_ request: RemoteDelegationStart) async throws -> RemoteDelegationSnapshot {
        do {
            return try await launch(request)
        } catch let error as LinkedDelegationError where error.isLaunchRejection {
            throw RemoteDelegationRejected(message: error.localizedDescription)
        }
    }

    private func launch(_ request: RemoteDelegationStart) async throws -> RemoteDelegationSnapshot {
        guard !request.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !request.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !request.providerInstanceId.isEmpty, !request.model.isEmpty else {
            throw LinkedDelegationError.invalidTask
        }
        let address = request.address
        let (environment, credential) = try target(address.environmentId)
        let project = try environment.project(for: request)
        let key = "tncode:delegate:\(address.taskId.uuidString.lowercased())"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = linkedDelegationDigest(try encoder.encode(request))
        // T3's launchCommandId hashes [MCP request namespace, clientRequestId].
        // Predicting this ID permits a read after a lost launch reply without sending the prompt again.
        let commandHash = linkedDelegationDigest(try encoder.encode(["client:\(credential.sessionId)", key]))
        let ceiling = request.runtimeMode.linkRank <= environment.maximumRuntimeMode.linkRank
            ? request.runtimeMode : environment.maximumRuntimeMode
        let proposed = Receipt(address: address, origin: environment.originURL, grant: credential.sessionId,
                               project: project, requestDigest: digest, threadId: "mcp:launch:\(commandHash)",
                               selection: Selection(request),
                               mode: ceiling, interaction: request.interactionMode)
        let receipt = try receipts.update(address) { existing in
            guard let existing else { return proposed }
            try existing.checkBinding(environment, credential)
            guard existing.requestDigest == digest, existing.project == project else {
                throw LinkedDelegationError.changedTask
            }
            return existing
        }
        if receipt.runId != nil || receipt.cancellation != nil {
            return try await status(address)
        }

        let connection = try await http.connect(environment: environment, credential: credential,
                                                mode: receipt.mode, interaction: receipt.interaction)
        defer { Task { await http.close(connection) } }
        let remoteProject: ProjectReply = try await http.call("t3_project_read",
            ProjectQuery(projectId: project.projectId), on: connection)
        guard remoteProject.id == project.projectId, remoteProject.workspaceRoot == project.workspaceRoot else {
            throw LinkedDelegationError.checkoutNotGranted
        }
        let current = try receipts.update(address) { existing in
            var receipt = try require(existing)
            if receipt.cancellation == nil { receipt.dispatched = true }
            return receipt
        }
        if current.cancellation != nil {
            return try await inspect(current, environment: environment, on: connection)
        }
        if current.runId != nil {
            return try await inspect(current, environment: environment, on: connection)
        }

        let launch: LaunchReply = try await http.call("t3_thread_launch",
            Launch(projectId: project.projectId, title: request.title, modelSelection: receipt.selection,
                   runtimeMode: request.inheritsRuntimeMode == true ? nil : receipt.mode, interactionMode: receipt.interaction,
                   workspaceStrategy: WorkspaceStrategy(isolation: request.isolation, worktree: project.worktree),
                   message: prompt(for: request), clientRequestId: key), on: connection)
        guard launch.threadId == receipt.threadId, launch.projectId == project.projectId,
              let runId = launch.runId, !runId.isEmpty else {
            throw LinkedDelegationError.unexpectedResponse
        }
        let launched = try recordRun(runId, address: address)
        return try await inspect(launched, environment: environment, on: connection)
    }

    func status(_ address: RemoteDelegationAddress) async throws -> RemoteDelegationSnapshot {
        try await follow(address, cancellation: nil)
    }

    func cancel(_ address: RemoteDelegationAddress, reason: String?) async throws -> RemoteDelegationSnapshot {
        let boundedReason = reason.map { String(decoding: $0.utf16.prefix(2_000), as: UTF16.self) }
        do {
            return try await follow(address, cancellation: Cancellation(reason: boundedReason))
        } catch LinkedDelegationError.missingLaunchReceipt {
            return RemoteDelegationSnapshot(taskId: address.taskId, status: .cancelled, summary: boundedReason)
        }
    }

    private func follow(_ address: RemoteDelegationAddress,
                        cancellation: Cancellation?) async throws -> RemoteDelegationSnapshot {
        let (environment, credential) = try target(address.environmentId)
        let receipt = try receipts.update(address) { existing in
            var receipt = try require(existing)
            try receipt.checkBinding(environment, credential)
            if receipt.cancellation == nil { receipt.cancellation = cancellation }
            return receipt
        }
        guard receipt.dispatched else { return snapshotBeforeLaunch(receipt) }
        let connection = try await http.connect(environment: environment, credential: credential,
                                                mode: receipt.mode, interaction: receipt.interaction)
        defer { Task { await http.close(connection) } }
        return try await inspect(receipt, environment: environment, on: connection)
    }

    private func inspect(_ receipt: Receipt, environment: LinkedEnvironmentConfiguration,
                         on connection: LinkedEnvironmentHTTP.MCP) async throws -> RemoteDelegationSnapshot {
        guard receipt.dispatched else { return snapshotBeforeLaunch(receipt) }
        let initial: ThreadRead
        do {
            initial = try await read(receipt, query: ReadQuery(threadId: receipt.threadId), on: connection)
        } catch LinkedDelegationError.threadNotFound where receipt.runId == nil {
            // The launch may still be committing.
            return snapshotBeforeLaunch(receipt)
        }
        guard let launchRunId = receipt.runId ?? initial.recentRuns.first(where: { $0.ordinal == 1 })?.runId else {
            if initial.recentRuns.isEmpty { return snapshotBeforeLaunch(receipt) }
            throw LinkedDelegationError.unexpectedResponse
        }
        let current = try recordRun(launchRunId, address: receipt.address)
        var run = try await followedRun(current, launchRunId: launchRunId, recent: initial.recentRuns, on: connection)
        if let cancellation = current.cancellation, !run.status.taskStatus.isTerminal {
            let interrupted: InterruptReply = try await http.call("t3_thread_interrupt",
                Interrupt(threadId: current.threadId, reason: cancellation.reason,
                          clientRequestId: "tncode:cancel:\(current.address.taskId.uuidString.lowercased())"),
                on: connection)
            guard interrupted.threadId == current.threadId else {
                throw LinkedDelegationError.unexpectedResponse
            }
            let refreshed = try await read(current, query: ReadQuery(threadId: current.threadId), on: connection)
            run = try await followedRun(current, launchRunId: launchRunId, recent: refreshed.recentRuns, on: connection)
        }
        var snapshot = RemoteDelegationSnapshot(taskId: current.address.taskId, status: run.status.taskStatus)
        let link = Self.threadURL(environment, threadId: current.threadId)
        snapshot.child = .init(environmentId: environment.environmentId, threadId: current.threadId,
                               label: environment.label, link: link.absoluteString)
        snapshot.runId = run.runId
        snapshot.providerInstanceId = run.providerInstanceId
        snapshot.model = run.model
        snapshot.executedModel = run.executedModel
        if snapshot.status.isTerminal {
            snapshot.summary = try await result(of: run, receipt: current, on: connection)
        } else if initial.thread.pendingRequestCount > 0 && current.cancellation == nil {
            let questions: Questions = try await http.call("t3_pending_request",
                PendingQuery(threadId: current.threadId), on: connection)
            snapshot.hasPendingQuestion = !questions.requestIds.isEmpty
        }
        return snapshot
    }

    private func followedRun(_ receipt: Receipt, launchRunId: String, recent: [Run],
                             on connection: LinkedEnvironmentHTTP.MCP) async throws -> Run {
        if let launch = recent.first(where: { $0.runId == launchRunId }), !launch.status.taskStatus.isTerminal {
            return launch
        }
        // The server may have resumed the original run after its own restart.
        let waited: WaitReply = try await http.call("t3_thread_wait",
            WaitQuery(threadId: receipt.threadId, runId: launchRunId), on: connection)
        guard waited.threadId == receipt.threadId, let waitedID = waited.runId else {
            throw LinkedDelegationError.unexpectedResponse
        }
        let result = waited.timedOut ? nil : waited.resultRun
        let runId = result?.runId ?? waitedID
        let observed = recent.first { $0.runId == runId }
        let status = waited.timedOut && waited.status.taskStatus.isTerminal ? .waiting : (result?.status ?? waited.status)
        return Run(runId: runId, ordinal: observed?.ordinal ?? 1, status: status,
                   providerInstanceId: observed?.providerInstanceId ?? receipt.selection.instanceId,
                   model: observed?.model ?? receipt.selection.model, executedModel: observed?.executedModel)
    }

    private func result(of run: Run, receipt: Receipt, on connection: LinkedEnvironmentHTTP.MCP) async throws -> String? {
        let failed = run.status == .failed
        var query = ReadQuery(threadId: receipt.threadId, view: failed ? "activity" : "messages",
                              limit: 100, maxCharsPerItem: 1)
        var reply: TimelineItem?
        var failure: TimelineItem?
        while true {
            let page = try await read(receipt, query: query, on: connection)
            for item in page.items where item.runId == run.runId {
                if item.type == "assistant_message" { reply = item }
                if failed && item.type == "error" { failure = item }
            }
            guard page.hasMore else { break }
            guard let next = page.nextPosition, next > query.afterPosition else {
                throw LinkedDelegationError.unexpectedResponse
            }
            query.afterPosition = next
        }
        guard let item = failure ?? reply else { return nil }

        var text = ""
        var offset = 0
        while true {
            let page = try await read(receipt, query: ReadQuery(threadId: receipt.threadId, itemId: item.itemId,
                                                               textOffset: offset, maxCharsPerItem: 20_000), on: connection)
            guard let part = page.items.first, part.itemId == item.itemId, part.runId == run.runId else {
                throw LinkedDelegationError.unexpectedResponse
            }
            text += part.text ?? ""
            guard part.textTruncated else { return text }
            guard let next = part.nextTextOffset, next > offset else { throw LinkedDelegationError.unexpectedResponse }
            offset = next
        }
    }

    private func read(_ receipt: Receipt, query: ReadQuery, on connection: LinkedEnvironmentHTTP.MCP) async throws -> ThreadRead {
        let read: ThreadRead = try await http.call("t3_thread_read", query, on: connection)
        guard read.thread.threadId == receipt.threadId, read.thread.projectId == receipt.project.projectId else {
            throw LinkedDelegationError.unexpectedResponse
        }
        return read
    }

    private func target(_ id: String) throws -> (LinkedEnvironmentConfiguration, LinkedEnvironmentHTTP.Credential) {
        guard let environment = try configuredEnvironments().first(where: { $0.environmentId == id }) else {
            throw LinkedDelegationError.environmentNotConfigured
        }
        guard let token = try readCredential(environment.credentialAccount(root: root)) else {
            throw LinkedDelegationError.pairingRequired
        }
        return (environment, try LinkedEnvironmentHTTP.Credential(token))
    }

    private func prompt(for request: RemoteDelegationStart) -> String {
        guard let role = request.role, role != "general" else { return request.task }
        return "Act as the \(role) sub-agent for this task.\n\n\(request.task)"
    }

    private func recordRun(_ runId: String, address: RemoteDelegationAddress) throws -> Receipt {
        try receipts.update(address) { existing in
            var receipt = try require(existing)
            guard receipt.runId == nil || receipt.runId == runId else { throw LinkedDelegationError.unexpectedResponse }
            receipt.runId = runId
            return receipt
        }
    }

    private func require(_ receipt: Receipt?) throws -> Receipt {
        guard let receipt else { throw LinkedDelegationError.missingLaunchReceipt }
        return receipt
    }

    private func snapshotBeforeLaunch(_ receipt: Receipt) -> RemoteDelegationSnapshot {
        let status: DelegatedTaskStatus = receipt.cancellation != nil && !receipt.dispatched ? .cancelled : .starting
        return .init(taskId: receipt.address.taskId, status: status,
                     providerInstanceId: receipt.selection.instanceId, model: receipt.selection.model)
    }

    private struct Selection: Codable {
        struct Option: Codable {
            let id: String
            let value: ModelOptionValue
        }
        let instanceId: String
        let model: String
        let options: [Option]?

        init(_ request: RemoteDelegationStart) {
            instanceId = request.providerInstanceId
            model = request.model
            options = request.options?.sorted(by: { $0.key < $1.key }).map { Option(id: $0.key, value: $0.value) }
        }
    }

    private struct Cancellation: Codable { let reason: String? }

    private struct Receipt: Codable {
        let address: RemoteDelegationAddress
        let origin: URL
        let grant: String
        let project: LinkedEnvironmentConfiguration.Project
        let requestDigest: String
        let threadId: String
        let selection: Selection
        let mode: DelegationRuntimeMode
        let interaction: DelegationInteractionMode
        var dispatched = false
        var runId: String?
        var cancellation: Cancellation?

        func checkBinding(_ environment: LinkedEnvironmentConfiguration, _ credential: LinkedEnvironmentHTTP.Credential) throws {
            guard origin == environment.originURL, grant == credential.sessionId else {
                throw LinkedDelegationError.changedGrant
            }
            guard environment.projects.contains(where: {
                $0.projectId == project.projectId && $0.workspaceRoot == project.workspaceRoot
            }) else { throw LinkedDelegationError.projectNotGranted }
            guard mode.linkRank <= environment.maximumRuntimeMode.linkRank else {
                throw LinkedDelegationError.modeNotGranted
            }
        }
    }

    private struct Receipts {
        let directory: URL

        func update(_ address: RemoteDelegationAddress, _ change: (Receipt?) throws -> Receipt) throws -> Receipt {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let id = address.taskId.uuidString.lowercased()
            let lock = open(directory.appendingPathComponent(id + ".lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(lock) }
            guard flock(lock, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let file = directory.appendingPathComponent(id + ".json")
            let prior: Data?
            do {
                prior = try Data(contentsOf: file)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                prior = nil
            }
            let old = try prior.map { try JSONDecoder().decode(Receipt.self, from: $0) }
            guard old == nil || old?.address == address else { throw LinkedDelegationError.changedTask }
            let updated = try change(old)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(updated)
            if data != prior { try data.write(to: file, options: .atomic) }
            return updated
        }
    }

    private struct Launch: Encodable {
        let projectId: String
        let title: String
        let modelSelection: Selection
        let runtimeMode: DelegationRuntimeMode?
        let interactionMode: DelegationInteractionMode
        let workspaceStrategy: WorkspaceStrategy
        let message: String
        let clientRequestId: String
    }

    private struct WorkspaceStrategy: Encodable {
        let type: String
        let baseRef: String?
        let startFromOrigin: Bool?

        init(isolation: DelegationIsolation, worktree: LinkedEnvironmentConfiguration.Project.Worktree?) {
            type = isolation == .worktree ? "worktree" : "root"
            baseRef = isolation == .worktree ? worktree?.baseRef : nil
            startFromOrigin = isolation == .worktree ? worktree?.startFromOrigin : nil
        }
    }

    private struct ProjectQuery: Encodable { let projectId: String }
    private struct ProjectReply: Decodable {
        let id: String
        let workspaceRoot: String
    }

    private struct LaunchReply: Decodable {
        let threadId: String
        let projectId: String
        let runId: String?
    }

    private struct ReadQuery: Encodable {
        let threadId: String
        var view = "messages"
        var afterPosition = -1
        var limit = 1
        var runLimit = 50
        var itemId: String?
        var textOffset: Int?
        var maxCharsPerItem = 1
    }

    private struct ThreadPresence: Decodable {
        struct Thread: Decodable { let threadId: String }
        let thread: Thread
    }

    private struct ThreadRead: Decodable {
        struct Thread: Decodable {
            let threadId: String
            let projectId: String
            let pendingRequestCount: Int
        }
        let thread: Thread
        let recentRuns: [Run]
        let items: [TimelineItem]
        let nextPosition: Int?
        let hasMore: Bool
    }

    private struct Run: Decodable {
        enum Status: String, Decodable {
            case preparing, queued, starting, running, waiting, completed, failed, cancelled, interrupted
            case rolledBack = "rolled_back"

            var taskStatus: DelegatedTaskStatus {
                switch self {
                case .preparing, .starting: .starting
                case .queued: .queued
                case .running: .running
                case .waiting: .waiting
                case .completed: .completed
                case .failed, .rolledBack: .failed
                case .cancelled: .cancelled
                case .interrupted: .interrupted
                }
            }
        }

        let runId: String
        let ordinal: Int
        let status: Status
        let providerInstanceId: String
        let model: String
        let executedModel: String?
    }

    private struct TimelineItem: Decodable {
        let itemId: String
        let runId: String?
        let type: String
        let text: String?
        let textTruncated: Bool
        let nextTextOffset: Int?
    }

    private struct PendingQuery: Encodable {
        let action = "list"
        let threadId: String
    }

    private struct Questions: Decodable { let requestIds: [String] }

    private struct Interrupt: Encodable {
        let threadId: String
        let stop = true
        let reason: String?
        let clientRequestId: String
    }

    private struct InterruptReply: Decodable {
        let threadId: String
        let runId: String?
    }

    private struct WaitQuery: Encodable {
        let threadId: String
        let runId: String
        let timeoutMs = 1
        let untilDelegatedWorkSettled = true
    }

    private struct WaitReply: Decodable {
        struct ResultRun: Decodable {
            let runId: String
            let status: Run.Status
        }
        let resultRun: ResultRun?
        let threadId: String
        let runId: String?
        let status: Run.Status
        let timedOut: Bool
    }

    private struct CapabilityQuery: Encodable { let search: String? }

    private struct PeerCapabilities: Decodable {
        struct Provider: Decodable {
            struct Model: Decodable {
                struct Option: Decodable {
                    let id: String
                    let values: [ModelOptionValue]
                    let `default`: ModelOptionValue?

                    var descriptor: ModelOptionDescriptor {
                        let choices = values.compactMap { value -> ModelOptionDescriptor.Choice? in
                            guard case .choice(let choice) = value else { return nil }
                            return .init(id: choice, label: choice)
                        }
                        return .init(id: id, label: id, type: choices.isEmpty ? .boolean : .select,
                                     options: choices.isEmpty ? nil : choices, currentValue: `default`)
                    }
                }
                let id: String
                let label: String?
                let options: [Option]?
            }
            let providerInstanceId: String
            let driverKind: String
            let displayName: String?
            let models: [Model]
            let omittedModels: Int?
            let runtimeModes: [DelegationRuntimeMode]?
            let canRunChildTask: Bool
        }
        let providers: [Provider]
        let runtimeMode: DelegationRuntimeMode
        let interactionMode: DelegationInteractionMode
    }
}

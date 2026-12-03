import Foundation
import Darwin

struct ChatMessage: Codable, Equatable, Identifiable {
    enum Role: String, Codable { case user, assistant }
    enum IncompleteReply: String, Codable { case interrupted, truncated }
    let id: String
    let role: Role
    let text: String
    var queuedID: UUID? = nil
    var canFork: Bool? = nil
    var incompleteReply: IncompleteReply? = nil
    var isProgress: Bool? = nil
    var submissionID: UUID? = nil
    var attachments: [SentAttachment]? = nil
}

/// A command in the composer's `/` and `$` menus: Pi RPC's get_commands with /compact first, or the skills of
/// Claude or Codex.
struct PiCommand: Codable, Equatable {
    enum Source: String, Codable { case builtin, `extension`, prompt, skill }
    let name: String
    var description: String? = nil
    let source: Source
    var scope: String? = nil
    /// A skill's SKILL.md, which tells a Codex plugin's skill apart.
    var path: String? = nil

    /// A skill's own name, without Pi's `skill:` prefix.
    var skillName: String? {
        source == .skill && name.hasPrefix("skill:") ? String(name.dropFirst("skill:".count)) : nil
    }
}

/// A line Pi adds to the turn: an extension's notification, or a notice from the app's own extension.
struct PiNotice: Decodable, Equatable {
    enum Level: String, Decodable { case info, warning, error }
    enum Code: String, Decodable {
        case projectUntrusted, skillUnreadable, compacted
        /// A secret card that ended, with its label: T3 Code's answered secret request in the work log.
        case secretSaved, secretDeclined, secretEnded
    }
    let level: Level
    var code: Code? = nil
    var text: String? = nil

    var message: String {
        switch code {
        case .projectUntrusted:
            String(localized: "Pi did not load project settings, extensions, skills, prompts, MCP servers or system prompt files for \(text ?? "") because the folder is not trusted. To load them, run pi in that folder, trust it or its parent with /trust, then start a new thread in the same folder. To trust every project, add --approve to the provider's Launch arguments in Settings; to keep them off without this notice, add --no-approve.")
        case .skillUnreadable: String(localized: "Could not load the skill at \(text ?? "").")
        case .compacted: String(localized: "Context compacted")
        case .secretSaved: "\(text ?? "") · " + String(localized: "Saved securely and kept private")
        case .secretDeclined: "\(text ?? "") · " + String(localized: "Declined")
        case .secretEnded: "\(text ?? "") · " + String(localized: "Request ended")
        case nil: text ?? ""
        }
    }
}

/// A notice shown in the transcript after the message it followed. Kept while the app runs, as T3 Code keeps
/// them in the thread's work log.
struct ThreadNotice: Identifiable, Equatable {
    let id = UUID()
    let notice: PiNotice
    let afterMessageID: String?
}

/// Text a Pi extension shows near the composer with `ctx.ui.setStatus`.
struct ExtensionStatus: Equatable {
    let key: String
    let text: String
}

/// A thread a message mentions with `@`. The agent reads it with read_thread from tncode's MCP server.
struct PiThreadContext: Encodable, Equatable {
    let threadID: UUID
    let title: String
    let sessionDir: String
}

enum PiEvent: Decodable {
    case credential(id: String, read: Bool)
    case modelCatalog([Provider: [String: String]], thinkingLevels: [Provider: [String: [ModelSettings.ThinkingLevel]]] = [:])
    case ready([ChatMessage], supportsImages: Bool = false, commands: [PiCommand] = [])
    case history([ChatMessage])
    case sentAttachment(requestID: UUID, ComposerAttachment.Payload?)
    case partial(String)
    case activity(String)
    case automationTool(AutomationToolRequest)
    case automationToolCancelled(AutomationToolCancellation)
    case pullRequestTool(PullRequestToolRequest)
    case pullRequestToolCancelled(PullRequestToolCancellation)
    case delegationTool(DelegationToolRequest)
    case delegationToolCancelled(PullRequestToolCancellation)
    case toolApproval(ToolApproval)
    case toolApprovalEnded(requestID: String)
    case notice(PiNotice)
    case extensionStatus(key: String, text: String?)
    case agentQuestion(AgentQuestionRequest)
    case agentQuestionEnded(AgentQuestionEnd)
    case agentQuestionRejected(AgentQuestionScope)
    case inputMode(turnID: UUID, PiInputMode)
    case queueRejected(turnID: UUID, queuedID: UUID, error: String? = nil)
    case compactionSkipped(turnID: UUID, queuedID: UUID)
    case forked(threadID: UUID, error: String?)
    /// `handled` is a message Pi took without recording it: /compact or an extension's command.
    case finished(turnID: UUID, [ChatMessage], error: String?, handled: Bool = false)
    case commitMessage(String)
    case reviewGuide(String)
    case fatal(String)
    /// agent-status.mjs: one agent's program checked, then `statusDone`.
    case agentStatus(AgentStatus)
    case statusDone

    private enum Field: String, CodingKey {
        case type, requestID, operation, messages, image, file, text, error, turnID, queuedID, mode, threadID, scope, models
        case thinkingLevels, commands, key, handled
    }
    private enum Capability: String, CodingKey { case supportsImages }
    private enum Kind: String, Decodable {
        case credential, modelCatalog, ready, history, sentImage, sentFile, partial, activity, toolApproval, finished, fatal
        case agentQuestion, agentQuestionEnded, agentQuestionRejected, commitMessage, reviewGuide
        case inputMode, queueRejected, compactionSkipped, forked
        case toolApprovalEnded, notice, extensionStatus, pullRequestTool, pullRequestToolCancelled
        case delegationTool, delegationToolCancelled
        case automationTool, automationToolCancelled
        case agentStatus, done
    }
    private enum Operation: String, Decodable { case exists, read }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        let kind = try fields.decode(Kind.self, forKey: .type)
        switch kind {
        case .credential:
            self = .credential(id: try fields.decode(String.self, forKey: .requestID),
                               read: try fields.decode(Operation.self, forKey: .operation) == .read)
        case .modelCatalog:
            let models = try fields.decode([String: [String: String]].self, forKey: .models)
            let levels = try fields.decodeIfPresent([String: [String: [String]]].self, forKey: .thinkingLevels) ?? [:]
            self = .modelCatalog(Dictionary(uniqueKeysWithValues: Provider.allCases.compactMap { provider in
                models[provider.rawValue].map { (provider, $0) }
            }), thinkingLevels: Dictionary(uniqueKeysWithValues: Provider.allCases.compactMap { provider in
                levels[provider.rawValue].map { models in
                    (provider, models.mapValues { levels in
                        levels.compactMap(ModelSettings.ThinkingLevel.init(rawValue:))
                            .filter(ModelSettings.ThinkingLevel.piLevels.contains)
                    })
                }
            }))
        case .ready:
            let capabilities = try decoder.container(keyedBy: Capability.self)
            // A command Pi adds later with a source this app does not know is left out, not the whole list.
            let commands = (try? fields.decodeIfPresent([Lenient<PiCommand>].self, forKey: .commands))??.compactMap(\.value)
            self = .ready(try fields.decode([ChatMessage].self, forKey: .messages),
                          supportsImages: try capabilities.decodeIfPresent(Bool.self, forKey: .supportsImages) ?? false,
                          commands: commands ?? [])
        case .history: self = .history(try fields.decode([ChatMessage].self, forKey: .messages))
        case .sentImage, .sentFile:
            self = .sentAttachment(requestID: try fields.decode(UUID.self, forKey: .requestID),
                                   try? fields.decode(ComposerAttachment.Payload.self, forKey: kind == .sentImage ? .image : .file))
        case .partial: self = .partial(try fields.decode(String.self, forKey: .text))
        case .activity: self = .activity(try fields.decode(String.self, forKey: .text))
        case .automationTool: self = .automationTool(try AutomationToolRequest(from: decoder))
        case .automationToolCancelled: self = .automationToolCancelled(try AutomationToolCancellation(from: decoder))
        case .pullRequestTool: self = .pullRequestTool(try PullRequestToolRequest(from: decoder))
        case .pullRequestToolCancelled: self = .pullRequestToolCancelled(try PullRequestToolCancellation(from: decoder))
        case .delegationTool: self = .delegationTool(try DelegationToolRequest(from: decoder))
        case .delegationToolCancelled: self = .delegationToolCancelled(try PullRequestToolCancellation(from: decoder))
        case .toolApproval: self = .toolApproval(try ToolApproval(from: decoder))
        case .toolApprovalEnded: self = .toolApprovalEnded(requestID: try fields.decode(String.self, forKey: .requestID))
        case .notice: self = .notice(try PiNotice(from: decoder))
        case .extensionStatus:
            self = .extensionStatus(key: try fields.decode(String.self, forKey: .key),
                                    text: try fields.decodeIfPresent(String.self, forKey: .text))
        case .agentQuestion: self = .agentQuestion(try AgentQuestionRequest(from: decoder))
        case .agentQuestionEnded: self = .agentQuestionEnded(try AgentQuestionEnd(from: decoder))
        case .agentQuestionRejected:
            self = .agentQuestionRejected(try fields.decode(AgentQuestionScope.self, forKey: .scope))
        case .inputMode:
            self = .inputMode(turnID: try fields.decode(UUID.self, forKey: .turnID),
                              try fields.decode(PiInputMode.self, forKey: .mode))
        case .queueRejected, .compactionSkipped:
            let turnID = try fields.decode(UUID.self, forKey: .turnID)
            let queuedID = try fields.decode(UUID.self, forKey: .queuedID)
            self = kind == .queueRejected
                ? .queueRejected(turnID: turnID, queuedID: queuedID,
                                 error: try fields.decodeIfPresent(String.self, forKey: .error))
                : .compactionSkipped(turnID: turnID, queuedID: queuedID)
        case .forked:
            self = .forked(threadID: try fields.decode(UUID.self, forKey: .threadID),
                           error: try fields.decodeIfPresent(String.self, forKey: .error))
        case .finished:
            self = .finished(turnID: try fields.decode(UUID.self, forKey: .turnID),
                             try fields.decode([ChatMessage].self, forKey: .messages),
                             error: try fields.decodeIfPresent(String.self, forKey: .error),
                             handled: try fields.decodeIfPresent(Bool.self, forKey: .handled) ?? false)
        case .commitMessage: self = .commitMessage(try fields.decode(String.self, forKey: .text))
        case .reviewGuide: self = .reviewGuide(try fields.decode(String.self, forKey: .text))
        case .fatal: self = .fatal(try fields.decode(String.self, forKey: .error))
        case .agentStatus: self = .agentStatus(try AgentStatus(from: decoder))
        case .done: self = .statusDone
        }
    }
}

struct OpenConversation: Encodable, Equatable {
    struct SideChatSource: Encodable, Equatable {
        let threadID: UUID
        let sessionDir: String
        let cutoff: String?
    }

    var type = "open"
    let cwd: String
    let sessionDir: String
    let threadID: String
    let config: ModelSettings? // Imported transcripts open without a model or credential route.
    let toolPermission: ToolPermission
    var forkMessageID: String?
    var requireHistory = false
    var sideChatSource: SideChatSource?
    /// The threads read_thread (tncode's MCP server) may open when a message mentions them.
    var readableThreads: [PiThreadContext]?
    var pullRequestTools: Bool? = nil
    var automationTools: Bool? = nil
    var automationContext: AutomationGitHubContext? = nil
    var delegationTools: Bool? = nil
    var interactionMode: DelegationInteractionMode? = nil
    /// The model's instance's Launch arguments, checked by `PiLaunchArguments`.
    var launchArgs: [String]?
    /// How Codex, Claude or GitHub Copilot starts; nil for Pi.
    var runtime: AgentRuntime?
}

struct ForkConversation: Encodable {
    let type = "fork"
    let threadID: UUID
    let messageID: String
}

struct ReadSentAttachment: Encodable {
    enum Kind: String, Encodable { case readSentImage, readSentFile }
    let type: Kind
    let requestID: UUID
    let messageID: String
    let attachmentID: UUID
}

struct SendPrompt: Encodable {
    let type = "prompt"
    let turnID: UUID
    let text: String
    var queuedID: UUID?
    var skipCompaction: Bool?
    var submissionID: UUID?
    var attachments: [ComposerAttachment]?
    var sideChatContext: String?
    /// After /clear: Pi starts this message on a fresh context. The transcript keeps the earlier messages.
    var freshContext: Bool?
    var threadContexts: [PiThreadContext]?
}

/// Decodes what it can and leaves the rest out.
struct Lenient<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
}
struct SendQueuedInput: Encodable {
    enum Kind: String, Encodable { case steer, skipCompaction }
    let type: Kind
    let turnID: UUID
    let queuedID: UUID
    var text: String?
    var attachments: [ComposerAttachment]?
}
struct CancelPrompt: Encodable { let type = "cancel"; let turnID: UUID }
struct GenerateCommitMessage: Encodable {
    let type = "generateCommitMessage"
    let config: ModelSettings
    let patch: String
    let style: CommitWritingSettings.Style
    let instructions: String?
    let relatedSubjects: String
    /// How Codex or Claude starts; nil for Pi.
    var runtime: AgentRuntime? = nil
}

struct GeneratePullRequestGuide: Encodable {
    let type = "generateReviewGuide"
    let config: ModelSettings
    let context: String
    let instructions: String
    let runtime: AgentRuntime?
}

struct CredentialResult: Encodable {
    var type = "credentialResult"
    let requestID: String
    var key: String?
    var exists: Bool?
    var error: Bool?
}

@MainActor
protocol PiConnection: AnyObject {
    var onEvent: ((PiEvent) -> Void)? { get set }
    var onClose: (() -> Void)? { get set }
    func send(_ command: any Encodable) throws
    func close()
}

typealias PiProcess = PiJSONProcess<PiEvent>

extension PiJSONProcess: PiConnection where Event == PiEvent {}

@MainActor
final class PiJSONProcess<Event: Decodable> {
    private let child = Process()
    private let input = Pipe()
    private let output = Pipe()
    var onEvent: ((Event) -> Void)?
    var onClose: (() -> Void)?

    convenience init(config: URL, cwd: String, loginDirectory: URL? = nil, script: String = "worker.mjs") throws {
        guard let resources = Bundle.main.resourceURL else { throw WorkspaceError("App resources are missing.") }
        let sidecar = resources.appendingPathComponent("Sidecar", isDirectory: true)
        try self.init(
            config: config, cwd: cwd,
            executable: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/node"),
            arguments: [sidecar.appendingPathComponent(script).path], loginDirectory: loginDirectory
        )
    }

    /// A helper for the agents that run on their own program (agent-worker.mjs, agent-status.mjs). They start with
    /// the user's login shell environment, as the agents do in a terminal, so their commands find the user's tools.
    convenience init(agentScript script: String, cwd: String) throws {
        guard let resources = Bundle.main.resourceURL else { throw WorkspaceError("App resources are missing.") }
        let sidecar = resources.appendingPathComponent("Sidecar", isDirectory: true)
        var environment = LoginShellEnvironment.available
        for key in ["NODE_OPTIONS", "ELECTRON_RUN_AS_NODE", "PI_CODING_AGENT_DIR", "PI_OFFLINE", "PI_TELEMETRY"] {
            environment.removeValue(forKey: key)
        }
        environment = environment.filter { !$0.key.hasPrefix("TNCODE_") }
        try self.init(
            config: nil, cwd: cwd,
            executable: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/node"),
            arguments: [sidecar.appendingPathComponent(script).path], environment: environment
        )
    }

    init(config: URL?, cwd: String, executable: URL, arguments: [String], loginDirectory: URL? = nil,
         environment: [String: String]? = nil) throws {
        child.executableURL = executable
        child.arguments = arguments
        child.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        if let environment {
            child.environment = environment
        } else if let config {
            try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            child.environment = LoginShellEnvironment.applyingToolSettings(from: LoginShellEnvironment.available, to: [
                "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                "PI_CODING_AGENT_DIR": config.path,
                // The user's own Pi folder: Pi reads its extensions, skills, prompt templates and folder trust there.
                "TNCODE_PI_HOME": PiHistoryDiscovery.localAgentDirectory.path,
                "PI_OFFLINE": "1",
                "PI_TELEMETRY": "0"
            ])
            if let loginDirectory {
                child.environment?["TNCODE_LOGIN_DIR"] = loginDirectory.path
            }
        }
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()

        let reader = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var line = Data()
            var bytes = [UInt8](repeating: 0, count: 16_384)
            let decoder = JSONDecoder()
            while true {
                let size = bytes.withUnsafeMutableBytes {
                    Darwin.read(reader.fileDescriptor, $0.baseAddress, $0.count)
                }
                if size < 0 && errno == EINTR { continue }
                guard size > 0 else { break }
                var unread = bytes.prefix(size)
                while let newline = unread.firstIndex(of: 10) {
                    line.append(contentsOf: unread[..<newline])
                    if let event = try? decoder.decode(Event.self, from: line) {
                        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
                    }
                    line.removeAll()
                    unread = unread[(newline + 1)...]
                }
                line.append(contentsOf: unread)
            }
            DispatchQueue.main.async { [weak self] in self?.onClose?() }
        }
    }

    func send(_ command: any Encodable) throws {
        var data = try JSONEncoder().encode(command)
        data.append(10)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    func close() {
        onEvent = nil
        onClose = nil
        try? input.fileHandleForWriting.close()
        let process = child
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { process.terminate() }
        }
    }
}

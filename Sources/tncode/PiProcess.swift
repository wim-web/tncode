import Foundation
import Darwin
import os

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
    /// The scheduled task that posted this message: its row offers Open automation.
    var automationTaskID: UUID? = nil
    /// A `/compact` the app sent on its own while the thread sat idle: the transcript shows it as the compaction.
    var idleCompaction: IdleCompactionReason? = nil
    /// The handoff this message's turn started with, when it carried the thread's history into a fresh session of
    /// the agent (agent-transcript.mjs).
    var handoffs: [TranscriptHandoff]? = nil
    /// The compactions the agent finished in this message's turn (agent-transcript.mjs).
    var compactions: [TranscriptCompaction]? = nil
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

/// One of the agent's background shells while it runs (claude-agent.mjs's claudeBackgroundTasks), as T3 Code's pending
/// background tasks: a command, or a monitor a Monitor call started, labelled with its description or command.
struct AgentBackgroundTask: Decodable, Equatable, Identifiable {
    enum Kind: String, Decodable { case command, monitor }

    let id: String
    let kind: Kind
    let label: String
    let startedAt: Date?
    /// The shell command, shown in Background work's details.
    let command: String?
    /// The file the agent writes the shell's output to, whose end the details show while it runs.
    let outputFile: String?

    init(id: String, kind: Kind, label: String, startedAt: Date? = nil, command: String? = nil, outputFile: String? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
        self.startedAt = startedAt
        self.command = command
        self.outputFile = outputFile
    }

    private enum Field: String, CodingKey { case id, kind, label, startedAt, command, outputFile }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        id = try fields.decode(String.self, forKey: .id)
        kind = try fields.decode(Kind.self, forKey: .kind)
        label = try fields.decodeIfPresent(String.self, forKey: .label) ?? ""
        startedAt = try fields.decodeIfPresent(Double.self, forKey: .startedAt).map { Date(timeIntervalSince1970: $0 / 1000) }
        command = try fields.decodeIfPresent(String.self, forKey: .command).flatMap { $0.isEmpty ? nil : $0 }
        outputFile = try fields.decodeIfPresent(String.self, forKey: .outputFile).flatMap {
            $0.hasPrefix("/") && $0.hasSuffix(".output") && !$0.contains("\0") ? $0 : nil
        }
    }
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
    /// How full the thread's context is now, or nil once the agent's session starts over without it (context-usage.mjs).
    case contextUsage(ThreadContextUsage?)
    /// A compaction the agent finished, and the tokens it left when the agent counted them.
    case contextCompaction(afterTokens: Int?)
    /// A model's context window the agent read, which later threads on the same provider start from.
    case contextWindow(model: String, tokens: Int)
    /// provider-subagents.mjs: one of the agent's own subagents as it is now.
    case subagent(ProviderSubagentUpdate)
    /// A message of that subagent's own conversation; a later one with the same id replaces it.
    case subagentMessage(ProviderSubagentMessage)
    /// What that subagent is doing now.
    case subagentActivity(nativeID: String, text: String)
    /// Every background shell of the agent that runs now, also between turns.
    case backgroundTasks([AgentBackgroundTask])
    /// The agent could not stop its background work.
    case backgroundWorkStopFailed
    case agentQuestion(AgentQuestionRequest)
    case agentQuestionEnded(AgentQuestionEnd)
    case agentQuestionRejected(AgentQuestionScope)
    case inputMode(turnID: UUID, PiInputMode)
    case queueRejected(turnID: UUID, queuedID: UUID, error: String? = nil)
    case compactionSkipped(turnID: UUID, queuedID: UUID)
    /// The user chose Don't ask again at Claude Code's resume prompt.
    case resumeCompactionDismissed
    case forked(threadID: UUID, error: String?)
    /// `handled` is a message Pi took without recording it: /compact or an extension's command.
    case finished(turnID: UUID, [ChatMessage], error: String?, handled: Bool = false)
    case commitMessage(String)
    case reviewGuide(String)
    /// pull-request-content.mjs: the title and body Git actions open a pull request with.
    case pullRequestContent(title: String, body: String)
    case fatal(String)
    /// agent-status.mjs: one agent's program checked, then `statusDone`.
    case agentStatus(AgentStatus)
    case statusDone

    private enum Field: String, CodingKey {
        case type, requestID, operation, messages, image, file, text, error, turnID, queuedID, mode, threadID, scope, models
        case thinkingLevels, commands, key, handled, usage, title, body, nativeId, afterTokens, model, tokens, tasks
    }
    private enum Capability: String, CodingKey { case supportsImages }
    private enum Kind: String, Decodable {
        case credential, modelCatalog, ready, history, sentImage, sentFile, partial, activity, toolApproval, finished, fatal
        case agentQuestion, agentQuestionEnded, agentQuestionRejected, commitMessage, reviewGuide, pullRequestContent
        case inputMode, queueRejected, compactionSkipped, resumeCompactionDismissed, forked
        case toolApprovalEnded, notice, extensionStatus, contextUsage, contextCompaction, contextWindow
        case pullRequestTool, pullRequestToolCancelled
        case delegationTool, delegationToolCancelled
        case automationTool, automationToolCancelled
        case subagent, subagentMessage, subagentActivity, backgroundTasks, backgroundWorkStopFailed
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
            self = .modelCatalog(Dictionary(models.compactMap { route, models in
                Provider(rawValue: route).map { ($0, models) }
            }) { first, _ in first }, thinkingLevels: Dictionary(levels.compactMap { route, models in
                Provider(rawValue: route).map { provider in
                    (provider, models.mapValues { levels in
                        levels.compactMap(ModelSettings.ThinkingLevel.init(rawValue:))
                            .filter(ModelSettings.ThinkingLevel.piLevels.contains)
                    })
                }
            }) { first, _ in first })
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
        case .contextUsage:
            self = .contextUsage(try fields.decodeIfPresent(ThreadContextUsage.self, forKey: .usage))
        case .contextCompaction:
            self = .contextCompaction(afterTokens: try fields.decodeIfPresent(Int.self, forKey: .afterTokens))
        case .contextWindow:
            self = .contextWindow(model: try fields.decode(String.self, forKey: .model),
                                  tokens: try fields.decode(Int.self, forKey: .tokens))
        case .subagent: self = .subagent(try ProviderSubagentUpdate(from: decoder))
        case .subagentMessage: self = .subagentMessage(try ProviderSubagentMessage(from: decoder))
        case .subagentActivity:
            self = .subagentActivity(nativeID: try fields.decode(String.self, forKey: .nativeId),
                                     text: try fields.decode(String.self, forKey: .text))
        case .backgroundTasks:
            // A kind this app does not know yet leaves out that task, not the whole list.
            self = .backgroundTasks(try fields.decode([Lenient<AgentBackgroundTask>].self, forKey: .tasks).compactMap(\.value))
        case .backgroundWorkStopFailed: self = .backgroundWorkStopFailed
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
        case .resumeCompactionDismissed: self = .resumeCompactionDismissed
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
        case .pullRequestContent:
            self = .pullRequestContent(title: try fields.decode(String.self, forKey: .title),
                                       body: try fields.decode(String.self, forKey: .body))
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
    /// The context windows the agent reported for models earlier in the app's run, by model id: Claude reads a model
    /// outside its catalog against it from the first reading (T3 Code's reportedContextWindows).
    var contextWindows: [String: Int]? = nil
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
    /// The scheduled task that sent this message, kept on it in the transcript (T3 Code's `scheduledTaskId`).
    var automationTaskID: UUID?
    /// Why the app sent this `/compact` on its own (T3 Code's `idleCompaction` on the message).
    var idleCompaction: IdleCompactionReason?
    /// A fork's merged-back conversation, which this turn reads ahead of the user's text. The transcript keeps only
    /// the text.
    var contextHandoff: PiContextHandoff?
    /// How the turn's reply streams (Sidecar/worker-output.mjs), read when it starts as T3 Code reads it.
    var responseStreaming: ResponseStreamingMode?
}

/// T3 Code's fork_delta_context handoff for one turn: the context block, and the fork that read_thread may open
/// for what the block leaves out.
struct PiContextHandoff: Encodable, Equatable {
    let context: String
    let thread: PiThreadContext?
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
/// Stops one of the agent's own subagents, where its provider can (Claude Code's stop_task).
struct StopSubagent: Encodable { let type = "stopSubagent"; let nativeId: String }
/// T3 Code's Stop on background work: between turns the agent ends its background shells, monitors and subagents.
struct StopBackgroundWork: Encodable { let type = "stopBackgroundWork" }

/// provider-subagents.mjs's report of one of the agent's own subagents.
struct ProviderSubagentUpdate: Decodable, Equatable {
    let nativeID: String
    let status: ProviderSubagentStatus
    var title: String?
    var prompt: String?
    var model: String?
    var effort: String?
    var progress: String?
    var result: String?
    var startedAt: Date?
    var completedAt: Date?
    /// Whether the agent can stop this subagent alone now.
    var stoppable = false

    private enum Key: String, CodingKey {
        case nativeId, status, title, prompt, model, effort, progress, result, startedAt, completedAt, stoppable
    }

    init(nativeID: String, status: ProviderSubagentStatus, title: String? = nil, prompt: String? = nil,
         model: String? = nil, effort: String? = nil, progress: String? = nil, result: String? = nil,
         startedAt: Date? = nil, completedAt: Date? = nil, stoppable: Bool = false) {
        self.nativeID = nativeID
        self.status = status
        self.title = title
        self.prompt = prompt
        self.model = model
        self.effort = effort
        self.progress = progress
        self.result = result
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.stoppable = stoppable
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        nativeID = try values.decode(String.self, forKey: .nativeId)
        status = try values.decode(ProviderSubagentStatus.self, forKey: .status)
        title = try values.decodeIfPresent(String.self, forKey: .title)
        prompt = try values.decodeIfPresent(String.self, forKey: .prompt)
        model = try values.decodeIfPresent(String.self, forKey: .model)
        effort = try values.decodeIfPresent(String.self, forKey: .effort)
        progress = try values.decodeIfPresent(String.self, forKey: .progress)
        result = try values.decodeIfPresent(String.self, forKey: .result)
        // Epoch milliseconds, as the Sidecar's clock reads them.
        startedAt = try values.decodeIfPresent(Double.self, forKey: .startedAt).map { Date(timeIntervalSince1970: $0 / 1000) }
        completedAt = try values.decodeIfPresent(Double.self, forKey: .completedAt)
            .map { Date(timeIntervalSince1970: $0 / 1000) }
        stoppable = try values.decodeIfPresent(Bool.self, forKey: .stoppable) ?? false
    }
}

/// A message of a provider subagent's own conversation: its prompt (user) or its own words (assistant).
struct ProviderSubagentMessage: Decodable, Equatable {
    let nativeID: String
    let id: String
    let role: ChatMessage.Role
    let text: String

    private enum Key: String, CodingKey { case nativeId, id, role, text }

    init(nativeID: String, id: String, role: ChatMessage.Role, text: String) {
        self.nativeID = nativeID
        self.id = id
        self.role = role
        self.text = text
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        nativeID = try values.decode(String.self, forKey: .nativeId)
        id = try values.decode(String.self, forKey: .id)
        role = try values.decode(ChatMessage.Role.self, forKey: .role)
        text = try values.decode(String.self, forKey: .text)
    }
}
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

/// pull-request-content.mjs: a pull request's title and body from the branch's commits and diff.
struct GeneratePullRequestContent: Encodable {
    let type = "generatePullRequestContent"
    let config: ModelSettings
    let baseBranch: String
    let headBranch: String
    let commitSummary: String
    let diffSummary: String
    let diffPatch: String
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

/// One field of a line a helper wrote that is no event the app knows: only a text field is read.
private struct DiagnosticLineField: Decodable {
    let text: String?

    init(from decoder: Decoder) throws {
        text = try? decoder.singleValueContainer().decode(String.self)
    }
}

extension PiEvent: DiagnosticSummarizing {
    /// The events that replace what a thread shows say how much they carry, and the agent's word on what it is
    /// doing is kept as it came.
    var diagnosticSummary: String? {
        switch self {
        case let .ready(messages, _, _): "ready with \(messages.count) messages"
        case let .history(messages): "history with \(messages.count) messages"
        case let .finished(_, messages, error, _):
            "finished with \(messages.count) messages" + (error == nil ? "" : " and an error")
        // What the agent says it is doing: a turn that has gone silent is then known to be on that.
        case let .activity(text): "activity: \(text.prefix(80))"
        case let .subagentActivity(_, text): "subagent activity: \(text.prefix(80))"
        default: nil
        }
    }
}

typealias PiProcess = PiJSONProcess<PiEvent>

extension PiJSONProcess: PiConnection where Event == PiEvent {}

@MainActor
final class PiJSONProcess<Event: Decodable> {
    private let child = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    /// The helper's name in the diagnostic log, such as `agent-worker.mjs [4242]`.
    private let source: String
    private let thread: UUID?
    private let closing = OSAllocatedUnfairLock(initialState: false)
    var onEvent: ((Event) -> Void)?
    var onClose: (() -> Void)?

    convenience init(config: URL, cwd: String, loginDirectory: URL? = nil, script: String = "worker.mjs",
                     thread: UUID? = nil) throws {
        guard let resources = Bundle.main.resourceURL else { throw WorkspaceError("App resources are missing.") }
        let sidecar = resources.appendingPathComponent("Sidecar", isDirectory: true)
        try self.init(
            config: config, cwd: cwd,
            executable: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/node"),
            arguments: [sidecar.appendingPathComponent(script).path], loginDirectory: loginDirectory, thread: thread
        )
    }

    /// A helper for the agents that run on their own program (agent-worker.mjs, agent-status.mjs). They start with
    /// the user's login shell environment, as the agents do in a terminal, so their commands find the user's tools.
    convenience init(agentScript script: String, cwd: String, thread: UUID? = nil) throws {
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
            arguments: [sidecar.appendingPathComponent(script).path], environment: environment, thread: thread
        )
    }

    /// `thread` is the thread the helper works for, if any. Its agent and every command it runs carry it in
    /// T3CODE_THREAD_ID, so Thread details' Servers can find the dev servers they start.
    init(config: URL?, cwd: String, executable: URL, arguments: [String], loginDirectory: URL? = nil,
         environment: [String: String]? = nil, thread: UUID? = nil) throws {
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
        // Without a thread, none inherited from whatever started tncode either.
        child.environment?[ThreadServerDiscovery.threadVariable] = thread?.uuidString
        child.standardInput = input
        child.standardOutput = output
        // The diagnostic log keeps what the helper says is wrong and how it ends: neither reaches the app otherwise.
        child.standardError = errors
        let log = DiagnosticLog.shared
        let name = arguments.last.map { URL(fileURLWithPath: $0).lastPathComponent } ?? executable.lastPathComponent
        self.thread = thread
        child.terminationHandler = { [closing] process in
            let end = process.terminationReason == .uncaughtSignal ? "was ended by signal \(process.terminationStatus)"
                : "exited with status \(process.terminationStatus)"
            let asked = closing.withLock { $0 } ? " after the app closed it" : " on its own"
            log.note(.helper, "\(name) [\(process.processIdentifier)] \(end)\(asked).", thread: thread)
        }
        do {
            try child.run()
        } catch {
            log.note(.helper, "\(name) could not start: \(error.localizedDescription)", thread: thread)
            throw error
        }
        let source = "\(name) [\(child.processIdentifier)]"
        self.source = source
        log.note(.helper, "\(source) started in \(cwd).", thread: thread)
        let errorOutput = DiagnosticErrorOutput(source: source, thread: thread, log: log)
        errors.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                errorOutput.finish()
                return
            }
            errorOutput.append(data)
        }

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
                        // Noted here, off the main thread: the log shows what arrived even when nothing handles it.
                        log.note(.helper, "\(source) sent \(Self.name(of: event)).", thread: thread, repeats: true)
                        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
                    } else if line.contains(where: { $0 > 32 }) {
                        log.note(.helper, "\(source) wrote a line the app does not read\(Self.kind(of: line)).",
                                 thread: thread, repeats: true)
                    }
                    line.removeAll()
                    unread = unread[(newline + 1)...]
                }
                line.append(contentsOf: unread)
            }
            log.note(.helper, "\(source) closed its output.", thread: thread)
            DispatchQueue.main.async { [weak self] in self?.onClose?() }
        }
    }

    /// What the diagnostic log calls an event: what it says of itself, or the name of its case.
    private nonisolated static func name(of event: Event) -> String {
        if let summary = (event as? any DiagnosticSummarizing)?.diagnosticSummary { return summary }
        return DiagnosticLog.caseName(of: event)
    }

    /// The `type` of a line that is JSON but no event the app knows, for the diagnostic log.
    private nonisolated static func kind(of line: Data) -> String {
        guard let type = (try? JSONDecoder().decode([String: DiagnosticLineField].self, from: line))?["type"]?.text else {
            return ""
        }
        return ": \(type.prefix(80))"
    }

    func send(_ command: any Encodable) throws {
        var data = try JSONEncoder().encode(command)
        data.append(10)
        // The command's type only: commands carry prompts and keys.
        DiagnosticLog.shared.note(.helper, "\(source) was sent \(type(of: command)).", thread: thread, repeats: true)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    func close() {
        closing.withLock { $0 = true }
        onEvent = nil
        onClose = nil
        try? input.fileHandleForWriting.close()
        let process = child
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { process.terminate() }
        }
    }
}

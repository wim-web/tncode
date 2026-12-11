import Foundation
import CryptoKit
import Darwin

/// Where a conversation runs: an agent on its own program, or Pi with one of its providers. Pi's providers come
/// from Pi itself (`PiCatalog`), so any of them can be added in Settings › Providers without a change here.
struct Provider: RawRepresentable, Hashable, Codable, Identifiable, Sendable {
    let rawValue: String

    /// Agents that run on their own program, as T3 Code runs them: Codex app-server, Claude Code, the Copilot CLI and
    /// OpenCode's server, whose models, the free ones of OpenCode Zen included, come from OpenCode itself.
    static let codex = Provider(known: "codex")
    static let claude = Provider(known: "claude")
    static let copilot = Provider(known: "copilot")
    static let opencode = Provider(known: "opencode")
    /// API keys saved before every Pi provider could be added keep their names; newer ones are `pi-key:<id>`.
    static let openai = Provider(known: "openai")
    static let anthropic = Provider(known: "anthropic")
    static let local = Provider(known: "local")
    static let piAnthropic = Provider(known: "pi:anthropic")
    static let piOpenAI = Provider(known: "pi:openai")
    static let piCodex = Provider(known: "pi:openai-codex")
    static let piCopilot = Provider(known: "pi:github-copilot")

    static let agents: [Provider] = [.codex, .claude, .copilot, .opencode]
    private static let claudeAccountPrefix = "claude:"
    private static let codexAccountPrefix = "codex:"
    private static let signInPrefix = "pi:"
    private static let apiKeyPrefix = "pi-key:"

    private init(known rawValue: String) { self.rawValue = rawValue }

    static func claudeAccount(_ id: UUID) -> Provider {
        Provider(known: claudeAccountPrefix + id.uuidString.lowercased())
    }

    static func codexAccount(_ id: UUID) -> Provider {
        Provider(known: codexAccountPrefix + id.uuidString.lowercased())
    }

    /// Another account of Claude or Codex (`family`), added in Settings › Providers with a home folder of its own.
    static func account(of family: Provider, _ id: UUID) -> Provider {
        family == .codex ? codexAccount(id) : claudeAccount(id)
    }

    init?(rawValue: String) {
        for (prefix, family) in [(Self.claudeAccountPrefix, Provider.claude), (Self.codexAccountPrefix, .codex)]
        where rawValue.hasPrefix(prefix) {
            guard let id = UUID(uuidString: String(rawValue.dropFirst(prefix.count))) else { return nil }
            self = .account(of: family, id)
            return
        }
        guard Self.agents.contains(Provider(known: rawValue)) || ["local", "openai", "anthropic"].contains(rawValue)
                || Self.piID(rawValue, after: Self.signInPrefix) != nil || Self.piID(rawValue, after: Self.apiKeyPrefix) != nil
        else { return nil }
        self.rawValue = rawValue
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        guard let provider = Provider(rawValue: value) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown provider \(value)"))
        }
        self = provider
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// A Pi provider's saved sign-in, such as `pi:kimi-coding`.
    static func piSignIn(_ id: String) -> Provider? { Provider(rawValue: signInPrefix + id) }
    /// A Pi provider's API key in the Keychain, such as `pi-key:opencode`.
    static func piAPIKey(_ id: String) -> Provider? {
        ["openai", "anthropic"].contains(id) ? Provider(known: id) : Provider(rawValue: apiKeyPrefix + id)
    }

    private static func piID(_ value: String, after prefix: String) -> String? {
        guard value.hasPrefix(prefix) else { return nil }
        let id = value.dropFirst(prefix.count)
        guard (1...64).contains(id.count), id.first != "-",
              id.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" })
        else { return nil }
        return String(id)
    }

    var id: Self { self }
    var isNamedClaudeAccount: Bool { rawValue.hasPrefix(Self.claudeAccountPrefix) }
    var isClaude: Bool { self == .claude || isNamedClaudeAccount }
    var isNamedCodexAccount: Bool { rawValue.hasPrefix(Self.codexAccountPrefix) }
    var isCodex: Bool { self == .codex || isNamedCodexAccount }
    /// An account added beside Claude's or Codex's own, which keeps its sign-in in a home folder of its own.
    var isNamedAccount: Bool { isNamedClaudeAccount || isNamedCodexAccount }
    /// The agent an instance is an account of, for the agents that take more than one: Claude and Codex.
    var accountFamily: Provider? { isClaude ? .claude : isCodex ? .codex : nil }
    /// Runs on the agent's own program (agent-worker.mjs) instead of Pi.
    var isAgent: Bool { isNamedAccount || Self.agents.contains(self) }
    var agentDriverID: String? { isAgent ? (accountFamily ?? self).rawValue : nil }
    /// Agents that can run a delegated task in Plan mode: Codex's plan collaboration mode and OpenCode's plan agent.
    var supportsPlanMode: Bool { isCodex || self == .opencode }
    /// Whether the instance starts turned on, as in T3 Code: OpenCode starts off until it is turned on in Settings.
    var isEnabledByDefault: Bool { self != .opencode }
    /// The Pi provider a saved sign-in uses.
    var piProviderID: String? { Self.piID(rawValue, after: Self.signInPrefix) }
    /// The Pi provider an API key is for.
    var piAPIKeyProviderID: String? {
        [.openai, .anthropic].contains(self) ? rawValue : Self.piID(rawValue, after: Self.apiKeyPrefix)
    }
    /// The Pi provider behind this instance, by sign-in or by API key.
    var piCatalogID: String? { piProviderID ?? piAPIKeyProviderID }
    var missingCredentialMessage: String {
        if isAgent { return String(localized: "Sign in with the \(label) CLI, then try again.") }
        if isRetired { return String(localized: "Sign in with ChatGPT in Settings › Providers.") }
        return piProviderID == nil ? String(localized: "Save an API key for this provider in Settings.")
            : String(localized: "Sign in to this account in Settings › Providers.")
    }
    /// The Providers instance that signs in for this provider's account.
    var signInProvider: Self? {
        switch self {
        case .openai, .piOpenAI: .piCodex
        case .anthropic: .piAnthropic
        default: piProviderID == nil ? nil : self
        }
    }
    var label: String {
        switch self {
        case _ where isCodex: "Codex"
        case _ where isClaude: "Claude"
        case .copilot: "GitHub Copilot"
        case .opencode: "OpenCode"
        case .openai: String(localized: "OpenAI (API key)")
        case .anthropic: String(localized: "Anthropic (API key)")
        case .local: String(localized: "Local OpenAI-compatible")
        case .piAnthropic: "Claude"
        case .piOpenAI: String(localized: "OpenAI models (ChatGPT sign-in)")
        case .piCodex: "ChatGPT"
        case .piCopilot: "GitHub Copilot"
        default: catalogLabel
        }
    }

    /// A Pi provider's sign-in under the name Pi gives it, and its API key under the provider's name.
    private var catalogLabel: String {
        if let id = piProviderID { return PiCatalog.current.provider(id)?.oauth?.name ?? id }
        let id = piAPIKeyProviderID ?? rawValue
        return String(localized: "\(PiCatalog.current.provider(id)?.name ?? id) (API key)")
    }
    var defaultModel: String {
        switch self {
        case _ where isCodex: "gpt-6.2-sol"
        case _ where isClaude: "claude-opus-5-5"
        case .copilot: "auto"
        case .opencode: "opencode/big-pickle"
        case .openai: "gpt-5-mini"
        case .anthropic: "claude-sonnet-4-6"
        case .local: "smollm2:135m"
        case .piOpenAI, .piCodex: "gpt-6.2-sol"
        case .piAnthropic: "claude-opus-5-5"
        case .piCopilot: "gpt-6.1-sol"
        default: piCatalogID.flatMap { PiCatalog.current.provider($0)?.defaultModel } ?? ""
        }
    }
}

struct ModelSettings: Codable, Equatable {
    /// A new workspace starts on ChatGPT through Pi.
    static let chatGPT = ModelSettings(provider: .piCodex, model: Provider.piCodex.defaultModel)
    enum ThinkingLevel: String, Codable, CaseIterable, Identifiable {
        case off, minimal, low, medium, high, xhigh, max
        /// Codex's level above Max.
        case ultra
        case persistent

        var id: Self { self }
        var label: String {
            switch self {
            case .off: "Off"
            case .minimal: "Minimal"
            case .low: "Low"
            case .medium: "Medium"
            case .high: "High"
            case .xhigh, .max: rawValue
            case .ultra: "Ultra"
            case .persistent: "Persistent"
            }
        }
    }

    var provider: Provider = .openai
    var model = Provider.openai.defaultModel
    var endpoint = "http://127.0.0.1:11434/v1"
    var contextWindow = 8192
    var localTools: Bool?
    var localImages: Bool?
    var thinkingLevel: ThinkingLevel?
    /// The agent's model options chosen for the thread by option id, such as Codex's `serviceTier` or Claude's
    /// `fastMode`; an option left out runs at the model's default.
    var options: [String: ModelOptionValue]?
    var piLoginProfile: String?

    enum CodingKeys: String, CodingKey {
        case provider, model, endpoint, contextWindow, localTools, localImages, thinkingLevel, options, piLoginProfile
    }

    var supportsTools: Bool { provider != .local || localTools == true }

    var account: String {
        if provider == .local { return "local:" + endpoint }
        if provider.piProviderID != nil, let piLoginProfile { return provider.rawValue + ":" + piLoginProfile }
        return provider.rawValue
    }

    struct Identity: Hashable {
        let account: String
        let model: String
    }

    var identity: Identity { Identity(account: account, model: model) }
    var displayModel: String { model }

    func validated() throws -> Self {
        var settings = self
        settings.model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider.piProviderID == nil { settings.piLoginProfile = nil }
        if !provider.isCodex, settings.thinkingLevel == .persistent { settings.thinkingLevel = nil }
        if provider == .copilot { settings.options?.removeValue(forKey: "allow_all") }
        // Only agents list model options.
        if !provider.isAgent || settings.options?.isEmpty == true { settings.options = nil }
        guard !settings.model.isEmpty else { throw WorkspaceError("Enter a model ID.") }
        guard provider == .local else { return settings }

        guard var url = URLComponents(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(), ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw WorkspaceError("Use a loopback URL such as http://127.0.0.1:11434/v1.")
        }
        guard (8192...2_000_000).contains(contextWindow) else {
            throw WorkspaceError("Enter a context window between 8,192 and 2,000,000 tokens.")
        }
        url.scheme = scheme
        url.host = host
        while url.percentEncodedPath.hasSuffix("/") { url.percentEncodedPath.removeLast() }
        guard let endpoint = url.string else { throw WorkspaceError("The local URL is invalid.") }
        settings.endpoint = endpoint
        settings.thinkingLevel = nil
        return settings
    }
}

extension ModelSettings.ThinkingLevel {
    /// Pi's `DEFAULT_THINKING_LEVEL`, for a thread that has not chosen an effort.
    static let conversationDefault: Self = .medium
    /// T3 Code's `DEFAULT_TEXT_GENERATION_REASONING_EFFORT`, for commit messages without a chosen effort.
    static let commitMessageDefault: Self = .low
    static let piLevels: [Self] = [.off, .minimal, .low, .medium, .high, .xhigh, .max]

    /// Pi's `clampThinkingLevel`, looking up before down. Persistent is outside that scale.
    func clamped(to levels: [Self]) -> Self {
        guard !levels.isEmpty, !levels.contains(self), let index = Self.allCases.firstIndex(of: self) else { return self }
        let candidates = levels.filter { $0 != .persistent }
        return Self.allCases[index...].first(where: candidates.contains)
            ?? Self.allCases[..<index].last(where: candidates.contains) ?? self
    }
}

/// A model's effort levels as the pickers list them, like T3 Code's reasoning option descriptor.
struct ModelEffort: Equatable {
    /// The levels Pi reports for the model. Fewer than two means it has no effort to choose.
    let levels: [ModelSettings.ThinkingLevel]
    /// The level it runs at: the chosen one, else the default, moved to one the model offers.
    let selected: ModelSettings.ThinkingLevel
    let defaultLevel: ModelSettings.ThinkingLevel

    var isChoosable: Bool { levels.count > 1 }
}

extension ModelSettings {
    /// The Codex app-server route tncode ran before every conversation moved to Pi.
    static let retiredCodexProvider = "codex-app-server"

    /// Settings saved with the Codex route open on ChatGPT through Pi; Codex's "auto" model becomes
    /// Pi's default ChatGPT model.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = ModelSettings()
        let codex = try values.decodeIfPresent(String.self, forKey: .provider) == Self.retiredCodexProvider
        provider = codex ? .piCodex : try values.decodeIfPresent(Provider.self, forKey: .provider) ?? fallback.provider
        let model = try values.decodeIfPresent(String.self, forKey: .model) ?? fallback.model
        self.model = codex && model == "auto" ? Provider.piCodex.defaultModel : model
        endpoint = try values.decodeIfPresent(String.self, forKey: .endpoint) ?? fallback.endpoint
        contextWindow = try values.decodeIfPresent(Int.self, forKey: .contextWindow) ?? fallback.contextWindow
        localTools = try values.decodeIfPresent(Bool.self, forKey: .localTools)
        localImages = try values.decodeIfPresent(Bool.self, forKey: .localImages)
        thinkingLevel = try values.decodeIfPresent(ThinkingLevel.self, forKey: .thinkingLevel)
        options = try values.decodeIfPresent([String: ModelOptionValue].self, forKey: .options)
        piLoginProfile = try values.decodeIfPresent(String.self, forKey: .piLoginProfile)
    }
}

enum ModelSettingsScope: Hashable {
    case workspace
    case project(UUID)
}

enum ThreadLocation: Codable, Equatable {
    case project
    case newWorktree(branch: String, base: String)
    case worktree(path: String, base: String?)

    var label: String {
        switch self {
        case .project: String(localized: "Local")
        case .newWorktree: String(localized: "New worktree")
        case .worktree: String(localized: "Worktree")
        }
    }

    func directory(in project: Project) -> String {
        switch self {
        case .project, .newWorktree: project.path
        case let .worktree(path, _): path
        }
    }

    var needsWorktree: Bool {
        if case .newWorktree = self { return true }
        return false
    }

    /// A new worktree whose base the app fills in: the default branch, else the checked-out branch.
    var awaitsDefaultBase: Bool {
        if case let .newWorktree(_, base) = self { return base.isEmpty }
        return false
    }

    /// The branch a thread's new worktree gets unless Thread workspace names another.
    static func defaultWorktreeBranch(for thread: UUID) -> String {
        "thread-" + thread.uuidString.prefix(8).lowercased()
    }
}

/// Where new threads start (T3 Code's `ThreadEnvMode`): the project folder or a new worktree.
enum ThreadEnvMode: String, Codable, CaseIterable {
    case local
    case worktree

    /// T3 Code's resolveEnvModeLabel.
    var title: String {
        switch self {
        case .local: "Current checkout"
        case .worktree: "New worktree"
        }
    }
}

/// Settings → Threads → Response streaming (T3 Code's ResponseStreamingMode): how a reply shows while the agent writes
/// it. Sidecar/assistant-streaming.mjs holds the reply back accordingly.
enum ResponseStreamingMode: String, Codable, CaseIterable {
    case turn
    case paragraph

    static let initial: Self = .paragraph

    var title: String {
        switch self {
        case .turn: String(localized: "Wait for the full response")
        case .paragraph: String(localized: "Show finished paragraphs")
        }
    }

    var summary: String {
        switch self {
        case .turn: String(localized: "Text appears once the agent finishes its turn.")
        case .paragraph: String(localized: "Each paragraph or code block appears as soon as it is complete.")
        }
    }
}

/// Settings → Threads → Start new threads with: whether a new draft takes the model last picked in a composer (T3 Code's
/// sticky model selection) or its project's own model first. The default model in Settings comes after both.
enum NewThreadModelPriority: String, Codable, CaseIterable {
    case lastPicked
    case project

    static let initial: Self = .lastPicked

    var title: String {
        switch self {
        case .lastPicked: String(localized: "Last picked model")
        case .project: String(localized: "Project model")
        }
    }

    var summary: String {
        switch self {
        case .lastPicked:
            String(localized: "New threads start with the model you last picked in a composer, even in projects with their own model.")
        case .project:
            String(localized: "New threads in a project with its own model start with it. Others start with the model you last picked.")
        }
    }
}

/// How a new draft in one project starts: Settings → Threads → Workspace, and Start from remote for a worktree.
struct NewThreadWorkspace: Equatable {
    var mode: ThreadEnvMode
    var startsFromRemote: Bool

    static let local = NewThreadWorkspace(mode: .local, startsFromRemote: false)

    /// A new worktree waits for its base, which the app reads from Git when the draft opens or sends.
    func apply(to thread: inout Conversation) {
        switch mode {
        case .local:
            thread.location = nil
            thread.worktreeStartsFromRemote = nil
        case .worktree:
            thread.location = .newWorktree(branch: ThreadLocation.defaultWorktreeBranch(for: thread.id), base: "")
            thread.worktreeStartsFromRemote = startsFromRemote
        }
    }

    func newDraft() -> Conversation {
        var thread = Conversation(id: UUID(), title: "New thread", isDraft: true)
        apply(to: &thread)
        return thread
    }
}

enum ThreadLocationChoice {
    case project
    case existing(path: String)
    case newWorktree
    case create(branch: String, base: String)

    func changes(_ location: ThreadLocation) -> Bool {
        switch (self, location) {
        case (.project, .project), (.newWorktree, .newWorktree):
            false
        case let (.existing(path), .worktree(current, _)):
            path != current
        case let (.create(branch, base), .newWorktree(currentBranch, currentBase)):
            branch.trimmingCharacters(in: .whitespacesAndNewlines) != currentBranch || base != currentBase
        default:
            true
        }
    }
}

enum ThreadShelf: String, Codable {
    case active, pinned, settled
}

struct WorktreeLaunch: Codable {
    enum Interruption: String, Codable {
        case cancel, workLocally
    }

    enum Stage: String, Codable {
        case createCheckout, openThread, sendPrompt

        var label: String {
            switch self {
            case .createCheckout: String(localized: "Create worktree")
            case .openThread: String(localized: "Open thread")
            case .sendPrompt: String(localized: "Send first message")
            }
        }
    }

    let prompt: String
    var id: UUID? = UUID()
    var originalDraft: String?
    var stage: Stage = .createCheckout
    var failure: String?
    var targetPath: String?
    var checkout: GitWorkspace.PendingCheckout?
    var interruption: Interruption?

    var awaitingHistory: Bool { stage == .sendPrompt && failure == nil }
    var canInterrupt: Bool { interruption == nil && !awaitingHistory }
}

/// How a thread's last turn ended, kept until the user views the thread: T3 Code's unseen completion (the sidebar's
/// Done) and its Failed.
enum UnseenTurnEnd: String, Codable {
    case done, failed
}

/// T3 Code's subagent statuses.
enum ProviderSubagentStatus: String, Codable, CaseIterable {
    case pending, running, waiting, idle, completed, failed, cancelled, interrupted

    /// T3 Code's isOrchestrationV2WorkActive: the subagent is still at work.
    var isWorking: Bool { self == .pending || self == .running || self == .waiting }

    /// A status this version does not know reads as interrupted, so the workspace still opens.
    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .interrupted
    }
}

struct Conversation: Codable, Identifiable {
    struct ComposerSubmission: Codable {
        let previousUserMessageID: String?
        var id: UUID?
    }

    struct ForkOrigin: Codable {
        let threadID: UUID
        let messageID: String
        /// The parent's reading at the fork point, on the parent's provider: the fork's context window until the fork
        /// reads its own (T3 Code's fork transfer `sourceTokenUsage`).
        var sourceContext: ThreadContextRecord? = nil
    }

    /// T3 Code's `delegatedFrom`: the thread on a linked environment whose agent delegated this one.
    struct DelegatedFrom: Codable, Equatable {
        let environmentID: String
        let threadID: String
        let title: String
    }

    /// A thread that a provider's own subagent runs in (Claude's Agent tool, Codex's spawnAgent, GitHub Copilot's task
    /// tool), as opposed to the child of an app-owned `delegate_task`. Its parent agent drives it, so it shows with a
    /// read-only footer instead of a composer and never starts an agent of its own (T3 Code's `origin:
    /// provider_native` subagent record, kept on its child thread).
    struct ProviderSubagent: Codable, Equatable {
        let parentThreadID: UUID
        /// The model and effort the provider reported for the subagent, when it reported them.
        var model: String?
        var effort: String?
        /// The provider's own id for it: Claude's task id, Codex's thread id, Copilot's tool call id.
        var nativeID: String? = nil
        /// The parent's agent, whose logo stands for the subagent.
        var provider: Provider? = nil
        var prompt: String? = nil
        var status: ProviderSubagentStatus? = nil
        /// Its last line of progress when its state last changed; the live one is WorkspaceModel's.
        var progress: String? = nil
        var result: String? = nil
        var startedAt: Date? = nil
        var completedAt: Date? = nil
        /// The parent's message it started after: its row in the parent's timeline follows that message.
        var parentMessageID: String? = nil

        var isWorking: Bool { status?.isWorking == true }
    }

    struct AutomaticTitleHistory: Codable {
        var messageCount = 0
        var recentMessageIDs: [String] = []

        mutating func record(_ messages: [ChatMessage], interval: Int) -> Bool {
            let previousCount = messageCount
            messageCount += messages.count
            let ids = recentMessageIDs + messages.map(\.id)
            recentMessageIDs = Array(ids.prefix(1)) + ids.dropFirst().suffix(3)
            return previousCount == 0 || (interval > 0 && (messageCount - 1) / interval > (previousCount - 1) / interval)
        }
    }

    enum TitleHistory: Codable {
        case automatic(AutomaticTitleHistory)
        case manual
    }

    enum TitleUpdate {
        case unchanged
        case recorded
        case generate([String])
    }

    let id: UUID
    var title: String
    var archived = false
    var lastActiveAt: Date?
    var location: ThreadLocation?
    var shelf: ThreadShelf?
    var isDraft: Bool?
    var worktreeLaunch: WorktreeLaunch?
    var worktreeStartsFromRemote: Bool?
    var composerText: String?
    var composerAttachments: [ComposerAttachment]?
    var composerSubmission: ComposerSubmission?
    var queuedMessages: [QueuedMessage]?
    var forkOrigin: ForkOrigin?
    var linkedPullRequests: [ThreadPullRequestLink]?
    var dismissedPullRequests: Set<GitHubPullRequestReference>?
    var pullRequestWatches: [ThreadPullRequestWatch]?
    var pullRequestWakes: [PullRequestWatchWake]?
    var linkedIssues: [ThreadIssueLink]?
    var automationRun: AutomationRun?
    var snoozedUntil: Date?
    var modelSelection: ModelSettings?
    var historyModel: ModelSettings? {
        didSet { if historyModel == nil { retainsHistoryModel = nil } }
    }
    /// A default changed during a turn. Keep its model for as long as the thread keeps that history.
    var retainsHistoryModel: Bool?
    var sideChats: [SideChat]?
    // Pi session files do not identify the authenticated account. Imported sessions are read-only.
    var importedPiSessionID: String?
    var sidebarAnchorAt: Date?
    var sidebarPinOrder: String?
    var sidebarActiveOrder: String?
    /// A turn that ended while the user wasn't viewing the thread. Saved, as T3 Code keeps a thread's last visit, so
    /// Done and Failed outlast a restart.
    var unseenTurnEnd: UnseenTurnEnd?
    var delegatedPermission: ToolPermission?
    var delegatedInteractionMode: DelegationInteractionMode?
    var delegatedFrom: DelegatedFrom?
    var providerSubagent: ProviderSubagent?
    /// Merge-backs from this thread's forks, oldest first (T3 Code's context transfers into the thread).
    var contextTransfers: [ContextTransfer]?
    var titleHistory: TitleHistory?
    var lastRewindID: UUID?

    private var hasUntitledTitle: Bool { ["New thread", "New conversation"].contains(title) }

    var automaticTitleHistory: AutomaticTitleHistory? {
        switch titleHistory {
        case .automatic(let history): history
        case .manual: nil
        case nil: hasUntitledTitle ? .init() : nil
        }
    }

    private static func titleFromPrompt(_ text: String) -> String {
        String((text.split(whereSeparator: \.isNewline).first ?? Substring(text)).prefix(54))
    }

    /// Earlier workspaces only stored the title. Recognize the first-prompt fallback, then count later sends from it.
    private func legacyTitleHistory(in history: [ChatMessage]) -> AutomaticTitleHistory? {
        guard titleHistory == nil, forkOrigin == nil, automationRun == nil,
              delegatedFrom == nil, providerSubagent == nil,
              let first = history.first(where: {
                  $0.role == .user && $0.automationTaskID == nil && $0.idleCompaction == nil
                      && !IdleCompaction.isCommand($0.text, attachments: $0.attachments?.count ?? 0)
              }),
              !first.text.isEmpty, title == Self.titleFromPrompt(first.text) else { return nil }
        return .init(messageCount: 1, recentMessageIDs: [first.id])
    }

    mutating func trackTitleMessages(in history: [ChatMessage], settings: ThreadTitleSettings,
                                     composerMessageID: String? = nil, panelSubmissionID: UUID? = nil) -> TitleUpdate {
        guard var tracking = automaticTitleHistory ?? legacyTitleHistory(in: history) else { return .unchanged }
        let queued = Set((queuedMessages ?? []).filter { $0.isTerminalReport != true }.map(\.id))
        let latest = tracking.recentMessageIDs.last.flatMap { id in history.lastIndex { $0.id == id } }
        let remaining = latest.map { history.suffix(from: history.index(after: $0)) } ?? history[...]
        let recorded = remaining.filter { message in
            guard message.role == .user, !tracking.recentMessageIDs.contains(message.id),
                  !IdleCompaction.isCommand(message.text, attachments: message.attachments?.count ?? 0)
            else { return false }
            return message.id == composerMessageID || message.queuedID.map(queued.contains) == true
                || (panelSubmissionID != nil && message.submissionID == panelSubmissionID)
        }
        guard !recorded.isEmpty else { return .unchanged }
        let shouldGenerate = tracking.record(recorded, interval: settings.interval)
        titleHistory = .automatic(tracking)
        guard settings.enabled, shouldGenerate else { return .recorded }
        let contextIDs = Set(tracking.recentMessageIDs)
        return .generate(history.compactMap { message -> String? in
            guard contextIDs.contains(message.id) else { return nil }
            return message.text.isEmpty ? message.attachments?.map(\.name).joined(separator: ", ") : message.text
        })
    }

    var workingLocation: ThreadLocation { location ?? .project }
    /// Untitled drafts store the English placeholder title; show it in the interface language.
    var displayTitle: String {
        hasUntitledTitle ? String(localized: "New thread") : title
    }
    var threadShelf: ThreadShelf { shelf ?? .active }
    var pullRequestLinks: [ThreadPullRequestLink] { linkedPullRequests ?? [] }
    var issueLinks: [ThreadIssueLink] { linkedIssues ?? [] }
    var hasGitHubLinks: Bool { !pullRequestLinks.isEmpty || !issueLinks.isEmpty }
    var hasDraftContent: Bool {
        composerText != nil || !(composerAttachments ?? []).isEmpty || hasGitHubLinks || modelSelection != nil
    }
    var canDiscardDraft: Bool {
        isDraft == true && !archived && worktreeLaunch == nil && composerSubmission == nil
    }

    /// A draft whose first message has not started out: it follows the model new threads start with until sending
    /// fixes one (`Workspace.pinNewThreadModels`).
    var awaitsFirstSend: Bool {
        isDraft == true && historyModel == nil && worktreeLaunch == nil && composerSubmission == nil
    }

    var canReuseForNewThread: Bool {
        canDiscardDraft && (composerText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (composerAttachments ?? []).isEmpty && !hasGitHubLinks
    }

    func snoozeStatus(at now: Date) -> ThreadSnoozeStatus? {
        guard !archived, let deadline = snoozedUntil else { return nil }
        if deadline > now { return .snoozed(until: deadline) }
        return threadShelf == .settled ? nil : .woke(at: deadline)
    }

    mutating func recordPrompt(_ text: String) {
        isDraft = false
        composerText = nil
        composerAttachments = nil
        composerSubmission = nil
        let now = Date()
        sidebarAnchorAt = sidebarAnchorAt ?? lastActiveAt ?? now
        lastActiveAt = now
        if threadShelf == .settled { shelf = .active }
        if hasUntitledTitle, let tracking = automaticTitleHistory, tracking.messageCount == 0 {
            titleHistory = .automatic(tracking)
            if !text.isEmpty { title = Self.titleFromPrompt(text) }
        }
    }
}

struct DraftProjectScope: Equatable {
    let projectID: UUID
    let threadID: UUID
    let revision: Int
}

struct ProjectPickerRequest: Identifiable {
    let id = UUID()
    let relinking: UUID?
    let startThread: Bool
    /// Where Browse opens: Settings › Add project starts in, or the folder of the project being relinked.
    let initialPath: String
    var draftOrigin: DraftProjectScope? = nil
    var promptLink: PromptLinkReview? = nil

    /// `initialPath` as a folder; a path that is not absolute or under `~` counts from the home folder.
    var browseDirectory: URL {
        let path = (initialPath as NSString).expandingTildeInPath
        let home = FileManager.default.homeDirectoryForCurrentUser
        return (path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true)
                                    : URL(fileURLWithPath: path, isDirectory: true, relativeTo: home)).standardizedFileURL
    }
}

enum ProjectSource {
    case localFolder(URL)
    /// Cloned with `ghq get`, or found under ghq's root when ghq already has it.
    case ghq(GhqRemote)
}

enum ProjectFolder {
    static func addProjectInitialPath(_ directory: String?) -> String {
        let path = directory ?? ""
        if path.isEmpty || path == "~" { return "~/" }
        let anchored = path.hasPrefix("/") || path.hasPrefix("~/") || path == "." || path == ".." ||
            path.hasPrefix("./") || path.hasPrefix("../")
        let start = anchored ? path : "~/" + path
        return start.hasSuffix("/") ? start : start + "/"
    }

    static func existing(at url: URL) throws -> URL {
        guard url.isFileURL else { throw WorkspaceError("Choose a local folder.") }
        let folder = url.resolvingSymlinksInPath().standardizedFileURL
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw WorkspaceError("Choose an existing folder.")
        }
        return folder
    }
}

struct Project: Codable, Identifiable {
    enum Kind: String, Codable {
        case scratch
    }

    let id: UUID
    var path: String
    var title: String
    /// Overrides by provider instance ID. A missing entry follows the provider's base.
    var toolPermissions: [String: ToolPermission]?
    /// Old project-wide settings, consumed by the workspace migration.
    var permission: ToolPermission?
    var allowEdits: Bool?
    var supervisedTools: Bool?
    var detached: Bool?
    var pinned: Bool?
    var inSidebarScope: Bool?
    var sidebarFolderCollapsed: Bool?
    var conversations: [Conversation] = []
    var selectedConversation: UUID?
    var createdAt: Date?
    var modelOverride: ModelSettings?
    var kind: Kind?
    var pendingPullRequestCheckouts: [PendingPullRequestCheckout]?
    var icon: ProjectIcon?
    /// Settings → Threads → Workspace for this project. Nil follows All projects.
    var threadEnvMode: ThreadEnvMode?
    /// Settings → Threads → Response streaming for this project. Nil follows All projects.
    var responseStreamingMode: ResponseStreamingMode?

    var isScratch: Bool { kind == .scratch }
    /// Scratch projects store the English placeholder title; show it in the interface language.
    var displayTitle: String { isScratch && title == "No project" ? String(localized: "No project") : title }

    var folderIsAvailable: Bool {
        path.hasPrefix("/") && !path.utf8.contains(0) &&
            (try? ProjectFolder.existing(at: URL(fileURLWithPath: path, isDirectory: true))) != nil
    }

    var lastActivity: Date {
        max(createdAt ?? .distantPast, conversations.compactMap(\.lastActiveAt).max() ?? .distantPast)
    }

    func previousWorktreePath(for thread: Conversation) -> String? {
        let currentPath = thread.workingLocation.directory(in: self)
        let previous = conversations.filter { candidate in
            guard candidate.id != thread.id, !candidate.archived, candidate.isDraft != true,
                  case let .worktree(path, _) = candidate.workingLocation else { return false }
            return path != currentPath
        }.max { ($0.lastActiveAt ?? .distantPast) < ($1.lastActiveAt ?? .distantPast) }
        return previous?.workingLocation.directory(in: self)
    }

    mutating func openLatestThreadOrDraft(startingIn start: NewThreadWorkspace) {
        let latest = conversations.filter { !$0.archived && $0.isDraft != true && $0.providerSubagent?.nativeID == nil }.max {
            ($0.lastActiveAt ?? .distantPast, $0.id.uuidString) < ($1.lastActiveAt ?? .distantPast, $1.id.uuidString)
        }
        if let latest, latest.threadShelf != .settled {
            selectedConversation = latest.id
        } else {
            selectDraft(startingIn: start)
        }
    }

    mutating func selectDraft(seed: Conversation) {
        conversations.insert(seed, at: 0)
        selectedConversation = seed.id
    }

    /// Opens an empty draft as it is, or a new draft that starts in `start`.
    mutating func selectDraft(startingIn start: NewThreadWorkspace) {
        if let empty = conversations.first(where: { $0.canDiscardDraft && !$0.hasDraftContent }) {
            selectedConversation = empty.id
            return
        }
        selectDraft(seed: start.newDraft())
    }

    /// New thread: an empty stored draft starts over in `start` unless it is already open (T3 Code's
    /// useHandleNewThread), and the open empty draft stays as it is.
    mutating func selectNewThreadDraft(viewedThread: UUID?, startingIn start: NewThreadWorkspace) {
        if let stored = conversations.firstIndex(where: { $0.isDraft == true && !$0.archived }),
           conversations[stored].canReuseForNewThread {
            let draft = conversations[stored]
            if draft.id == viewedThread {
                selectedConversation = draft.id
                return
            }
            if draft.workingLocation == .project || draft.workingLocation.needsWorktree {
                start.apply(to: &conversations[stored])
                selectedConversation = draft.id
                return
            }
        }
        if let viewedThread, conversations.contains(where: { $0.id == viewedThread && $0.canReuseForNewThread }) {
            selectedConversation = viewedThread
        } else {
            selectDraft(seed: start.newDraft())
        }
    }

    mutating func openSavedDraft(startingIn start: NewThreadWorkspace) {
        let saved = conversations.filter {
            $0.isDraft == true && !$0.archived && ($0.hasDraftContent || $0.worktreeLaunch != nil)
        }
        if let draft = saved.first(where: { $0.id == selectedConversation }) ?? saved.first {
            selectedConversation = draft.id
        } else {
            selectDraft(startingIn: start)
        }
    }

    func permissionOverride(for provider: Provider) -> ToolPermission? {
        toolPermissions?[provider.rawValue]
    }

    mutating func setPermissionOverride(_ permission: ToolPermission?, for provider: Provider) {
        var overrides = toolPermissions ?? [:]
        overrides[provider.rawValue] = permission
        toolPermissions = overrides.isEmpty ? nil : overrides
    }
}

struct Workspace: Codable {
    var automationTasks: [AutomationTask]?
    var activeProject: Project? {
        projects.first { $0.id == selectedProject && $0.detached != true }
    }
    /// The model the open thread runs on. `selectable` stands in for a choice whose provider is turned off.
    func effectiveModel(selectable: (ModelSettings) -> ModelSettings = { $0 }) -> ModelSettings {
        guard let project = activeProject else { return selectable(newThreadModel(in: nil)) }
        let thread = project.conversations.first { $0.id == project.selectedConversation }
        return modelSettings(for: thread, in: project, selectable: selectable)
    }

    /// A thread's own choice; else, for a draft not sent yet, the model new threads start with; else its project's,
    /// else the workspace default. `selectable` stands in for a choice whose provider is turned off. A started thread
    /// leaves the account its history belongs to only for a model picked in it, an agent's or Pi's: a default that
    /// changed elsewhere, or a stand-in, does not move it.
    func modelSettings(for thread: Conversation?, in project: Project,
                       selectable: (ModelSettings) -> ModelSettings = { $0 }) -> ModelSettings {
        let inherited = thread?.awaitsFirstSend == false ? project.modelOverride ?? model : newThreadModel(in: project)
        let retained = thread?.retainsHistoryModel == true ? thread?.historyModel : nil
        let choice = selectable(thread?.modelSelection ?? retained ?? inherited)
        guard let owner = thread?.historyModel else { return choice }
        guard let validated = try? choice.validated() else { return owner }
        if validated.account == owner.account { return choice }
        let picked = thread?.modelSelection.flatMap { try? $0.validated() }
        return picked?.account == validated.account ? choice : owner
    }

    /// The model a new draft starts with: the last composer pick and the project's own model, in the order
    /// Settings → Threads → Start new threads with sets, then the workspace default.
    func newThreadModel(in project: Project?) -> ModelSettings {
        let own = project?.modelOverride
        switch newThreadModelPriority ?? .initial {
        case .lastPicked: return lastPickedModel ?? own ?? model
        case .project: return own ?? lastPickedModel ?? model
        }
    }

    /// A draft's first send fixes the model it started on, as T3 Code creates the thread with the draft's model, so
    /// a later pick elsewhere can't move it. A draft that started on its project's model keeps following it.
    mutating func pinNewThreadModels(leaving previous: Workspace) {
        guard previous.lastPickedModel != nil else { return }
        for before in previous.projects {
            let drafts = before.conversations.filter { $0.modelSelection == nil && $0.awaitsFirstSend }.map(\.id)
            guard !drafts.isEmpty, let p = projects.firstIndex(where: { $0.id == before.id }) else { continue }
            let started = previous.newThreadModel(in: before)
            guard started != before.modelOverride ?? previous.model else { continue }
            for id in drafts {
                guard let t = projects[p].conversations.firstIndex(where: { $0.id == id }),
                      projects[p].conversations[t].modelSelection == nil,
                      !projects[p].conversations[t].awaitsFirstSend else { continue }
                projects[p].conversations[t].modelSelection = started
            }
        }
    }

    var projects: [Project] = []
    var selectedProject: UUID?
    var lastUsedProject: UUID?
    var model = ModelSettings()
    /// The model, effort and options last picked in a composer (T3 Code's sticky model selection). Changing the
    /// default model in Settings forgets it.
    var lastPickedModel: ModelSettings?
    /// Settings → Threads → Start new threads with. Nil puts the last pick first.
    var newThreadModelPriority: NewThreadModelPriority?
    var commitWriting: CommitWritingSettings?
    var pullRequestGuide: PullRequestGuideSettings?
    var threadTitles: ThreadTitleSettings?
    var threadPullRequestPreferences: ThreadPullRequestPreferences?
    var welcomeCompleted: Bool?
    var addProjectBaseDirectory: String?
    var confirmThreadArchive: Bool?
    var worktreesDirectory: String?
    var newWorktreesStartFromRemote: Bool?
    /// Settings → Threads → Workspace for All projects. Nil starts new threads in the current checkout.
    var defaultThreadEnvMode: ThreadEnvMode?
    /// Settings → Threads → Response streaming for All projects. Nil shows finished paragraphs.
    var responseStreamingMode: ResponseStreamingMode?
    var stashedPrompts: [StashedPrompt]?
    var threadLinkID: UUID?
    var snoozedShelfExpanded: Bool?
    var snoozeOptions: [ThreadSnoozeSchedule.Option]?
    /// Starred models, shared by the composer's model picker and Settings → Providers.
    var favoriteModels: [FavoriteModel]?
    /// Settings → Providers, keyed by `Provider.rawValue`.
    var providers: [String: ProviderPreferences]?
    /// Settings → Providers' Pi rows (`Provider.rawValue`) in the order they were added from Pi's catalog. Nil until
    /// the first launch that lists the rows already set up or in use.
    var piProviders: [String]?
    /// Settings → Providers → Advanced → Compact idle threads, the default each Claude instance can override. Nil is
    /// When you return.
    var idleCompaction: IdleCompactionMode?
    /// The instances (`Provider.rawValue`) whose resume prompt the user answered Don't ask again: the composer no
    /// longer offers to compact before sending in their threads, as T3 Code remembers it on the device.
    var dismissedResumeCompaction: [String]?
    /// The old new-project default, consumed by the permission migration.
    var defaultToolPermission: ToolPermission?
    /// Settings → Threads → Tool approvals: the names of tncode's own tools (`AppToolApproval`) that run without
    /// asking. Nil asks before all of them.
    var toolsWithoutApproval: [String]?
    /// Named sets of projects the sidebar's project filter switches between, in the order they were made.
    var projectGroups: [ProjectGroup]?
    /// Whether the grouped sidebar's last heading, the projects in no group, is closed.
    var ungroupedProjectsCollapsed: Bool?
    var delegatedTasks: [DelegatedTask]?

    var startNewWorktreesFromRemote: Bool { newWorktreesStartFromRemote ?? true }
    /// Where new threads in `project` start: its own Workspace setting, else the one for All projects.
    /// Threads without a project have no repository, so they always start in their folder.
    func newThreadWorkspace(for project: Project) -> NewThreadWorkspace {
        let mode = project.isScratch ? .local : project.threadEnvMode ?? defaultThreadEnvMode ?? .local
        return NewThreadWorkspace(mode: mode, startsFromRemote: startNewWorktreesFromRemote)
    }
    /// How replies in `projectID`'s threads stream: its own setting, else the one for All projects.
    func responseStreaming(forProject projectID: UUID?) -> ResponseStreamingMode {
        projects.first { $0.id == projectID }?.responseStreamingMode ?? responseStreamingMode ?? .initial
    }
    /// The instance's settings, its switch resolved: an instance that starts off is off until it is turned on.
    func preferences(for provider: Provider) -> ProviderPreferences {
        var preferences = providers?[provider.rawValue] ?? ProviderPreferences(
            enabled: provider.isNamedAccount ? false : nil
        )
        if preferences.enabled == nil, !provider.isEnabledByDefault { preferences.enabled = false }
        return preferences
    }

    func basePermission(for provider: Provider) -> ToolPermission {
        (preferences(for: provider).toolPermission ?? .builtIn(for: provider)).compatible(with: provider)
    }

    func resolvePermission(for provider: Provider?, in project: Project?, ceiling: ToolPermission = .fullAccess,
                           restriction: ToolPermissionResolution.Source? = nil) -> ToolPermissionResolution {
        guard let provider else { return .init(mode: .supervised, source: restriction ?? .provider) }
        let override = project?.permissionOverride(for: provider)
        let mode = (override ?? basePermission(for: provider)).limited(by: ceiling).compatible(with: provider)
        return .init(mode: mode, source: restriction ?? (override == nil ? .provider : .project))
    }

    mutating func removePermissionOverrides(for provider: Provider) {
        for index in projects.indices { projects[index].setPermissionOverride(nil, for: provider) }
    }

    fileprivate mutating func migrateProjectPermissions() {
        guard defaultToolPermission != nil ||
            projects.contains(where: { $0.permission != nil || $0.supervisedTools != nil || $0.allowEdits != nil }) else { return }

        let piIDs = piProviders ?? Provider.legacyPiInstances.map(\.rawValue)
        var instances = Set(Provider.agentInstances + (piIDs + (providers ?? [:]).keys)
            .compactMap(Provider.init(rawValue:)))
        let defaults = [lastPickedModel, commitWriting?.writerModel, pullRequestGuide?.model, threadTitles?.model]
        instances.formUnion(defaults.compactMap { $0?.provider })
        instances.insert(model.provider)
        instances.formUnion(projects.compactMap { $0.modelOverride?.provider })
        instances.formUnion((delegatedTasks ?? []).map { $0.model.provider })
        for project in projects {
            for thread in project.conversations {
                instances.formUnion([thread.modelSelection?.provider, thread.historyModel?.provider].compactMap { $0 })
                instances.formUnion((thread.sideChats ?? []).map { $0.model.provider })
            }
        }
        let inherited = instances.filter { preferences(for: $0).toolPermission == nil }
        if let legacyDefault = defaultToolPermission, legacyDefault != .fullAccess {
            var all = providers ?? [:]
            for provider in inherited {
                let mode = legacyDefault.compatible(with: provider)
                guard mode != basePermission(for: provider) else { continue }
                all[provider.rawValue, default: ProviderPreferences()].toolPermission = mode
            }
            providers = all.isEmpty ? nil : all
        }
        defaultToolPermission = nil
        for index in projects.indices {
            let project = projects[index]
            let legacy: ToolPermission? = if let mode = project.permission { mode }
            else if project.supervisedTools == true { .supervised }
            else if project.allowEdits == true { .fullAccess }
            else { nil }
            if let legacy {
                for provider in inherited where project.permissionOverride(for: provider) == nil {
                    let mode = legacy.compatible(with: provider)
                    if mode == .fullAccess && basePermission(for: provider) == .fullAccess { continue }
                    projects[index].setPermissionOverride(mode, for: provider)
                }
            }
            projects[index].permission = nil
            projects[index].supervisedTools = nil
            projects[index].allowEdits = nil
        }
    }

    var namedClaudeAccounts: [Provider] { namedAccounts(of: .claude) }

    /// The accounts added beside Claude's or Codex's own (`family`), by display name.
    func namedAccounts(of family: Provider) -> [Provider] {
        (providers ?? [:]).keys.sorted().compactMap(Provider.init(rawValue:))
            .filter { $0.isNamedAccount && $0.accountFamily == family }.sorted {
                let order = preferences(for: $0).displayName?.localizedStandardCompare(
                    preferences(for: $1).displayName ?? "")
                guard let order, order != .orderedSame else { return $0.rawValue < $1.rawValue }
                return order == .orderedAscending
            }
    }

    var agentProviders: [Provider] {
        Provider.agentInstances.flatMap { [$0] + namedAccounts(of: $0) }
    }
    var effectiveSnoozeOptions: [ThreadSnoozeSchedule.Option] {
        snoozeOptions ?? ThreadSnoozeSchedule.defaultOptions
    }
    var threadPullRequests: ThreadPullRequestPreferences { threadPullRequestPreferences ?? .defaults }
    /// Whether an agent's call to tncode's tool `name` still stops for approval under Settings → Threads → Tool
    /// approvals. A tool the setting does not list keeps asking.
    func asksApproval(forTool name: String) -> Bool { !(toolsWithoutApproval ?? []).contains(name) }

    private struct DeviceDefaultSetting {
        let name: () -> String
        let isChanged: (Workspace) -> Bool
        let reset: (inout Workspace) -> Void
    }

    private static let deviceDefaultSettings: [DeviceDefaultSetting] = [
        .init(name: { String(localized: "Snooze options") },
              isChanged: { $0.effectiveSnoozeOptions != ThreadSnoozeSchedule.defaultOptions },
              reset: { $0.snoozeOptions = nil }),
        .init(name: { String(localized: "Start new threads with") },
              isChanged: { $0.newThreadModelPriority != nil },
              reset: { $0.newThreadModelPriority = nil }),
        .init(name: { String(localized: "New thread mode") },
              isChanged: { $0.defaultThreadEnvMode != nil },
              reset: { $0.defaultThreadEnvMode = nil }),
        .init(name: { String(localized: "Start from remote") },
              isChanged: { !$0.startNewWorktreesFromRemote },
              reset: { $0.newWorktreesStartFromRemote = nil }),
        .init(name: { String(localized: "Add project base directory") },
              isChanged: { $0.addProjectBaseDirectory?.isEmpty == false },
              reset: { $0.addProjectBaseDirectory = nil }),
        .init(name: { String(localized: "Response streaming") },
              isChanged: { $0.responseStreamingMode != nil },
              reset: { $0.responseStreamingMode = nil }),
        .init(name: { String(localized: "Automatic thread titles") },
              isChanged: { $0.threadTitles.map { $0 != .init() } ?? false },
              reset: { $0.threadTitles = nil }),
        .init(name: { String(localized: "Archive confirmation") },
              isChanged: { $0.confirmThreadArchive == true },
              reset: { $0.confirmThreadArchive = nil }),
        .init(name: { String(localized: "Automatically watch linked pull requests") },
              isChanged: { $0.threadPullRequests.watchNewLinks },
              reset: { $0.threadPullRequestPreferences?.watchNewLinks = false }),
        .init(name: { String(localized: "Watched pull request changes") },
              isChanged: { $0.threadPullRequests.watchReactions != nil },
              reset: { $0.threadPullRequestPreferences?.watchReactions = nil }),
        .init(name: { String(localized: "Proactive pull request panels") },
              isChanged: { $0.threadPullRequests.proactivePanels },
              reset: { $0.threadPullRequestPreferences?.proactivePanels = false }),
        .init(name: { String(localized: "Auto-settle merged threads") },
              isChanged: { !$0.threadPullRequests.settleOnMerge },
              reset: { $0.threadPullRequestPreferences?.settleOnMerge = true }),
        .init(name: { String(localized: "Auto-settle inactive threads") },
              isChanged: { $0.threadPullRequests.inactivityDays != nil },
              reset: { $0.threadPullRequestPreferences?.inactivityDays = nil }),
        .init(name: { String(localized: "Keep threads with a linked pull request") },
              isChanged: { $0.threadPullRequests.keepPullRequests },
              reset: { $0.threadPullRequestPreferences?.keepPullRequests = false }),
        .init(name: { String(localized: "Tool approvals") },
              isChanged: { !($0.toolsWithoutApproval ?? []).isEmpty },
              reset: { $0.toolsWithoutApproval = nil }),
    ]

    var changedDeviceSettingNames: [String] {
        Self.deviceDefaultSettings.compactMap { $0.isChanged(self) ? $0.name() : nil }
    }

    mutating func resetDeviceDefaults() -> Bool {
        var changed = false
        for setting in Self.deviceDefaultSettings where setting.isChanged(self) {
            setting.reset(&self)
            changed = true
        }
        return changed
    }
}

/// A named set of projects, such as Personal or Work, that the sidebar's project filter switches to in one
/// step. T3 Code has no such thing. A project can belong to several groups. Threads without a project count as
/// one member, kept as `includesScratch` because the folder that stands for them changes as they come and go.
struct ProjectGroup: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    var projectIDs: [UUID] = []
    var includesScratch: Bool?
    /// Whether the group's heading in the grouped sidebar is closed.
    var sidebarCollapsed: Bool?

    func contains(_ project: Project) -> Bool {
        project.isScratch ? includesScratch == true : projectIDs.contains(project.id)
    }

    /// The group's projects among `projects`, in their order.
    func members(in projects: [Project]) -> [Project] {
        projects.filter(contains)
    }
}

/// A model starred in the composer's model picker.
struct FavoriteModel: Codable, Equatable {
    let account: String
    let model: String
}

struct PendingConversationHistory: Codable {
    let projectID: UUID
    let threadID: UUID
}

struct WorkspaceError: LocalizedError {
    let message: String
    /// Fixed messages are translated; messages built at runtime fall back to English.
    init(_ message: String) { self.message = NSLocalizedString(message, comment: "") }
    var errorDescription: String? { message }
}

enum WorkspaceStoreError: LocalizedError {
    case inUse(URL, Int32)
    case access(URL, Error)
    case invalidIndex(missing: Bool, canRestore: Bool, previousReadError: Error?)

    var canRestore: Bool {
        if case .invalidIndex(_, let canRestore, _) = self { return canRestore }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .inUse:
            String(localized: "This workspace is open in another tncode process.")
        case let .access(file, error):
            String(localized: "Could not access \(file.lastPathComponent). \(error.localizedDescription)")
        case let .invalidIndex(missing, canRestore, _):
            (missing ? String(localized: "The workspace index is missing.") : String(localized: "The workspace index is damaged."))
                + (canRestore ? "" : String(localized: " A readable, valid previous index is unavailable."))
        }
    }

    func diagnosticLines(root: URL) -> [String] {
        switch self {
        case let .inUse(file, code):
            [localizedDescription, String(localized: "Lock: \(file.path)")]
                + Self.accessDetails(NSError(domain: NSPOSIXErrorDomain, code: Int(code)))
        case let .access(file, error):
            [String(localized: "Could not access \(file.lastPathComponent)."), String(localized: "Path: \(file.path)")] + Self.accessDetails(error)
        case let .invalidIndex(_, _, previousReadError):
            [localizedDescription,
             String(localized: "Index: \(root.appendingPathComponent(WorkspaceStore.indexName).path)"),
             String(localized: "Previous index: \(root.appendingPathComponent(WorkspaceStore.previousIndexName).path)")]
                + (previousReadError.map(Self.accessDetails) ?? [])
        }
    }

    private static func accessDetails(_ error: Error) -> [String] {
        if let error = error as? WorkspaceStoreFileError { return [error.localizedDescription] }
        let reported = error as NSError
        let underlying = reported.userInfo[NSUnderlyingErrorKey] as? NSError
        // Error userInfo can contain input from the workspace. Use system descriptions for the codes only.
        return ([reported] + (underlying.map { [$0] } ?? [])).compactMap { error in
            guard error.domain == NSPOSIXErrorDomain || error.domain == NSCocoaErrorDomain else { return nil }
            let systemError = NSError(domain: error.domain, code: error.code)
            return "\(systemError.domain) \(systemError.code): \(systemError.localizedDescription)"
        }
    }
}

private enum WorkspaceStoreFileError: LocalizedError {
    case notRegularFile, archiveMismatch

    var errorDescription: String? {
        switch self {
        case .notRegularFile: String(localized: "Expected a regular file.")
        case .archiveMismatch: String(localized: "The archive already contains different data.")
        }
    }
}

final class WorkspaceStore {
    static let indexName = "workspace.json"
    static let previousIndexName = "workspace.previous.json"

    let root: URL
    private let lock: Int32

    init(root: URL) throws {
        self.root = root
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw WorkspaceStoreError.access(root, error)
        }
        let file = root.appendingPathComponent(".lock")
        let lock = Darwin.open(file.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw Self.accessError(file, errno) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            Darwin.close(lock)
            if code == EWOULDBLOCK { throw WorkspaceStoreError.inUse(file, code) }
            throw Self.accessError(file, code)
        }
        self.lock = lock
    }

    deinit { Darwin.close(lock) }

    private var index: URL { root.appendingPathComponent(Self.indexName) }
    private var previousIndex: URL { root.appendingPathComponent(Self.previousIndexName) }
    private var pendingHistory: URL { root.appendingPathComponent(".pending-fork.json") }
    private var pendingRewind: URL { root.appendingPathComponent(".pending-rewind.json") }
    var config: URL { root.appendingPathComponent("pi-config", isDirectory: true) }

    private func pullRequestGuideFile(for reference: GitHubPullRequestReference) -> URL {
        let key = SHA256.hash(data: Data(reference.url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return root.appendingPathComponent("review-guide-\(key).json")
    }

    func loadPullRequestGuide(for reference: GitHubPullRequestReference) throws -> PullRequestGuide? {
        guard let data = try read(pullRequestGuideFile(for: reference)) else { return nil }
        guard let guide = try? JSONDecoder().decode(PullRequestGuide.self, from: data),
              guide.reference == reference, guide.stops.indices.contains(guide.position) else {
            throw PullRequestGuideError.invalidSavedGuide
        }
        return guide
    }

    func savePullRequestGuide(_ guide: PullRequestGuide) throws {
        try write(JSONEncoder().encode(guide), to: pullRequestGuideFile(for: guide.reference))
    }

    private func decodeIndex(_ data: Data) -> Workspace? {
        guard var workspace = try? JSONDecoder().decode(Workspace.self, from: data) else { return nil }
        workspace.migrateProjectPermissions()
        return workspace
    }

    func load(restoringPrevious: Bool = false, initialModel: @autoclosure () -> ModelSettings = ModelSettings()) throws -> Workspace {
        let current = try read(index)
        if let current, let workspace = decodeIndex(current) {
            try recoverRewind(in: workspace, indexData: current)
            return workspace
        }

        let previous: Data?
        let previousReadError: Error?
        do {
            previous = try read(previousIndex)
            previousReadError = nil
        } catch WorkspaceStoreError.access(_, let error) where current != nil {
            previous = nil
            previousReadError = error
        }
        if current == nil && previous == nil && !restoringPrevious, try read(pendingRewind) == nil {
            return Workspace(model: initialModel())
        }
        let workspace = previous.flatMap(decodeIndex)
        guard restoringPrevious, let previous, let workspace else {
            throw WorkspaceStoreError.invalidIndex(missing: current == nil, canRestore: workspace != nil,
                                                   previousReadError: previousReadError)
        }

        if let current { try ensureCorruptIndexArchived(current) }
        try write(previous, to: index)
        try recoverRewind(in: workspace, indexData: previous)
        return workspace
    }

    func save(_ workspace: Workspace) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let updated = try encoder.encode(workspace)
        if let current = try read(index) {
            guard let saved = decodeIndex(current) else {
                throw WorkspaceError("The workspace index is damaged. Reopen the workspace to recover it.")
            }
            if try encoder.encode(saved) == updated { return }
            try write(current, to: previousIndex)
        } else if try read(previousIndex) != nil {
            throw WorkspaceError("The workspace index is missing. Reopen the workspace to recover it.")
        }
        try write(updated, to: index)
    }

    private var piCatalogFile: URL { root.appendingPathComponent("pi-catalog.json") }

    /// The last catalog the bundled Pi listed, so provider names and models are there at launch. A damaged file reads
    /// as none.
    func loadPiCatalog() -> PiCatalog? {
        guard let data = (try? read(piCatalogFile)) ?? nil,
              let catalog = try? JSONDecoder().decode(PiCatalog.self, from: data), !catalog.providers.isEmpty else { return nil }
        return catalog
    }

    func savePiCatalog(_ catalog: PiCatalog) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try write(encoder.encode(catalog), to: piCatalogFile)
    }

    private var contextUsageFile: URL { root.appendingPathComponent("context-usage.json") }

    /// The threads' context readings for Thread details, by thread. A damaged file, or a record this version cannot
    /// read, reads as none.
    func loadContextUsage() -> [UUID: ThreadContextRecord] {
        guard let data = (try? read(contextUsageFile)) ?? nil,
              let saved = try? JSONDecoder().decode([String: Lenient<ThreadContextRecord>].self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: saved.compactMap { key, record in
            UUID(uuidString: key).flatMap { id in record.value.map { (id, $0) } }
        })
    }

    func saveContextUsage(_ records: [UUID: ThreadContextRecord]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let saved = Dictionary(uniqueKeysWithValues: records.map { ($0.key.uuidString, $0.value) })
        try write(encoder.encode(saved), to: contextUsageFile)
    }

    private var pendingIssueCommentsFile: URL { root.appendingPathComponent("pending-issue-comments.json") }

    private func pendingIssueComments() throws -> [String: PendingIssueComment] {
        guard let data = try read(pendingIssueCommentsFile) else { return [:] }
        return try JSONDecoder().decode([String: PendingIssueComment].self, from: data)
    }

    func pendingIssueComment(for reference: GitHubIssueReference) throws -> PendingIssueComment? {
        try pendingIssueComments()[reference.url.absoluteString]
    }

    func setPendingIssueComment(_ comment: PendingIssueComment?, for reference: GitHubIssueReference) throws {
        var pending = try pendingIssueComments()
        pending[reference.url.absoluteString] = comment
        try write(JSONEncoder().encode(pending), to: pendingIssueCommentsFile)
    }

    private var pendingIssueCreationsFile: URL { root.appendingPathComponent("pending-issue-creations.json") }

    private func pendingIssueCreations() throws -> [String: PendingIssueCreation] {
        guard let data = try read(pendingIssueCreationsFile) else { return [:] }
        return try JSONDecoder().decode([String: PendingIssueCreation].self, from: data)
    }

    private func issueCreationKey(_ input: GitHubIssueCreation, in repository: GitHubRepository) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let digest = SHA256.hash(data: try encoder.encode(input)).map { String(format: "%02x", $0) }.joined()
        return repository.slug + "/" + digest
    }

    func pendingIssueCreation(_ input: GitHubIssueCreation, in repository: GitHubRepository) throws -> PendingIssueCreation? {
        try pendingIssueCreations()[issueCreationKey(input, in: repository)]
    }

    func setPendingIssueCreation(_ creation: PendingIssueCreation?, input: GitHubIssueCreation, in repository: GitHubRepository) throws {
        var pending = try pendingIssueCreations()
        pending[try issueCreationKey(input, in: repository)] = creation
        try write(JSONEncoder().encode(pending), to: pendingIssueCreationsFile)
    }

    private func ensureCorruptIndexArchived(_ data: Data) throws {
        // Reuse the archive if a prior recovery stopped before replacing the index.
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let archive = root.appendingPathComponent("workspace.corrupt-\(digest).json")
        if let saved = try read(archive) {
            guard saved == data else {
                throw WorkspaceStoreError.access(archive, WorkspaceStoreFileError.archiveMismatch)
            }
        } else {
            try write(data, to: archive)
        }
    }

    private func read(_ file: URL) throws -> Data? {
        let fd = Darwin.open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw Self.accessError(file, code)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.accessError(file, errno) }
        guard info.st_mode & S_IFMT == S_IFREG else {
            throw WorkspaceStoreError.access(file, WorkspaceStoreFileError.notRegularFile)
        }
        do {
            return try handle.readToEnd() ?? Data()
        } catch {
            throw WorkspaceStoreError.access(file, error)
        }
    }

    private func write(_ data: Data, to file: URL) throws {
        do {
            try data.write(to: file, options: .atomic)
        } catch {
            throw WorkspaceStoreError.access(file, error)
        }
    }

    private static func accessError(_ file: URL, _ code: Int32) -> WorkspaceStoreError {
        .access(file, NSError(domain: NSPOSIXErrorDomain, code: Int(code)))
    }

    func history(project: UUID, conversation: UUID) -> URL {
        Self.historyComponents(project: project, conversation: conversation).reduce(root) {
            $0.appendingPathComponent($1, isDirectory: true)
        }
    }

    func hasSavedHistory(project: UUID, conversation: UUID) -> Bool {
        let directory = history(project: project, conversation: conversation)
        do {
            return try FileManager.default.contentsOfDirectory(atPath: directory.path).contains {
                // Pi's session, tncode's own history of a Codex, Claude or GitHub Copilot thread, or the earlier Codex route's.
                $0.hasSuffix(".jsonl") || $0 == "messages.ndjson" || $0 == "codex-thread.json"
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        } catch {
            return true
        }
    }

    func installRewind(project: UUID, thread: UUID, request: UUID, persist: () throws -> Void) throws {
        let workspace = try load()
        guard let conversation = workspace.projects.first(where: { $0.id == project })?
            .conversations.first(where: { $0.id == thread }), conversation.lastRewindID != request else {
            throw WorkspaceStoreError.access(pendingRewind, POSIXError(.EINVAL))
        }
        let target = WorkspaceRewind.Target(project: project, thread: thread, request: request)
        try target.withHistory(in: root) { history in
            let rewind = try WorkspaceRewind(target: target, history: history)
            try rewind.writeJournal(in: history) { try write(JSONEncoder().encode(rewind), to: pendingRewind) }
            do {
                try rewind.install(in: history)
                try persist()
            } catch {
                if try finishInstallingRewind(rewind) { return }
                throw error
            }
            guard try finishInstallingRewind(rewind) else {
                throw WorkspaceStoreError.access(pendingRewind, POSIXError(.EINVAL))
            }
        }
    }

    func discardStagedRewind(project: UUID, thread: UUID, request: UUID) {
        let target = WorkspaceRewind.Target(project: project, thread: thread, request: request)
        do {
            if try readRewind()?.target.request == request { return }
            try target.withHistory(in: root) { try target.discardStage(in: $0) }
        } catch { }
    }

    func recoverRewind() throws {
        guard let rewind = try readRewind() else { return }
        let (workspace, data) = try rewindWorkspace()
        try recoverRewind(rewind, committed: WorkspaceStore.rewindWasCommitted(rewind, in: workspace), indexData: data)
    }

    private func readRewind() throws -> WorkspaceRewind? {
        guard let data = try read(pendingRewind) else { return nil }
        do {
            return try JSONDecoder().decode(WorkspaceRewind.self, from: data)
        } catch {
            throw WorkspaceStoreError.access(pendingRewind, error)
        }
    }

    private func rewindWorkspace() throws -> (Workspace, Data) {
        guard let data = try read(index), let workspace = decodeIndex(data) else {
            throw WorkspaceError("The workspace index is damaged. Reopen the workspace to recover it.")
        }
        return (workspace, data)
    }

    private func finishInstallingRewind(_ rewind: WorkspaceRewind) throws -> Bool {
        let (workspace, data) = try rewindWorkspace()
        let committed = Self.rewindWasCommitted(rewind, in: workspace)
        if committed {
            // Cleanup can be retried on reconnect or startup once the index and history agree.
            try? recoverRewind(rewind, committed: true, indexData: data)
        } else {
            try recoverRewind(rewind, committed: false, indexData: data)
        }
        return committed
    }

    private func recoverRewind(in workspace: Workspace, indexData: Data) throws {
        if let rewind = try readRewind() {
            try recoverRewind(rewind, committed: Self.rewindWasCommitted(rewind, in: workspace), indexData: indexData)
        }
    }

    private static func rewindWasCommitted(_ rewind: WorkspaceRewind, in workspace: Workspace) -> Bool {
        workspace.projects.first(where: { $0.id == rewind.target.project })?.conversations
            .first(where: { $0.id == rewind.target.thread })?.lastRewindID == rewind.target.request
    }

    private func recoverRewind(_ rewind: WorkspaceRewind, committed: Bool, indexData: Data) throws {
        if committed {
            // Both indexes must describe the replacement before the original history is removed.
            if try read(previousIndex) != indexData { try write(indexData, to: previousIndex) }
            if let data = try? read(contextUsageFile),
               var records = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               records.removeValue(forKey: rewind.target.thread.uuidString) != nil {
                try write(JSONSerialization.data(withJSONObject: records, options: .sortedKeys), to: contextUsageFile)
            }
        }
        do {
            try rewind.recover(in: root, committed: committed)
            try FileManager.default.removeItem(at: pendingRewind)
        } catch {
            throw WorkspaceStoreError.access(pendingRewind, error)
        }
    }

    func sideChatHistory(_ scope: SideChatScope) throws -> URL {
        let root = root.resolvingSymlinksInPath().standardizedFileURL
        let folder = Self.sideChatComponents(scope).reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
        guard folder.resolvingSymlinksInPath().path == folder.path else {
            throw WorkspaceError("The side chat history must be inside this workspace.")
        }
        return folder
    }

    func prepareHistory(_ pending: PendingConversationHistory, in workspace: Workspace) throws {
        try recoverHistory(in: workspace)
        let directory = try historyDirectory(for: pending)
        guard !FileManager.default.fileExists(atPath: directory.path) else {
            throw WorkspaceError("A history folder already exists for this conversation. Try again.")
        }
        try write(JSONEncoder().encode(pending), to: pendingHistory)
        try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    func writeImportedHistory(_ data: Data, to pending: PendingConversationHistory) throws {
        let file = try historyDirectory(for: pending).appendingPathComponent(pending.threadID.uuidString + ".jsonl")
        let fd = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.accessError(file, errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            throw WorkspaceStoreError.access(file, error)
        }
    }

    /// The history a fork starts with: Pi's session file, or tncode's own history of a thread on an agent's program
    /// beside the file that names the agent (agent-transcript.mjs's writeFork).
    func forkHasHistory(_ fork: PendingConversationHistory) throws -> Bool {
        let directory = try historyDirectory(for: fork)
        func hasContent(_ name: String) -> Bool {
            let info = try? directory.appendingPathComponent(name).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            return info?.isRegularFile == true && (info?.fileSize ?? 0) > 0
        }
        return hasContent(fork.threadID.uuidString + ".jsonl")
            || (hasContent(WorkspaceHistory.agentMessagesFile) && hasContent(WorkspaceHistory.agentThreadFile))
    }

    func recoverHistory(in workspace: Workspace) throws {
        guard let data = try read(pendingHistory) else { return }
        let pending = try JSONDecoder().decode(PendingConversationHistory.self, from: data)
        let project = workspace.projects.first { $0.id == pending.projectID }
        if project?.conversations.contains(where: { $0.id == pending.threadID }) != true {
            let directory = try historyDirectory(for: pending)
            // What a fork that never finished left: Pi's session file, or an agent thread's two files.
            for name in [pending.threadID.uuidString + ".jsonl", WorkspaceHistory.agentMessagesFile,
                         WorkspaceHistory.agentThreadFile] {
                let file = directory.appendingPathComponent(name)
                if unlink(file.path) != 0 && errno != ENOENT { throw Self.accessError(file, errno) }
            }
            if rmdir(directory.path) != 0 && errno != ENOENT {
                throw Self.accessError(directory, errno)
            }
            if project == nil {
                let parent = directory.deletingLastPathComponent()
                if rmdir(parent.path) != 0 && errno != ENOENT && errno != ENOTEMPTY {
                    throw Self.accessError(parent, errno)
                }
            }
        }
        try FileManager.default.removeItem(at: pendingHistory)
    }

    private func historyDirectory(for pending: PendingConversationHistory) throws -> URL {
        let root = root.resolvingSymlinksInPath().standardizedFileURL
        let directory = Self.historyComponents(project: pending.projectID, conversation: pending.threadID).reduce(root) {
            $0.appendingPathComponent($1, isDirectory: true)
        }
        guard directory.resolvingSymlinksInPath().path == directory.path else {
            throw WorkspaceError("The conversation history folder must be inside this workspace.")
        }
        return directory
    }

    static func historyComponents(project: UUID, conversation: UUID) -> [String] {
        ["sessions", project.uuidString, conversation.uuidString]
    }

    static func sideChatComponents(_ scope: SideChatScope) -> [String] {
        historyComponents(project: scope.projectID, conversation: scope.parentID) + ["side-chats", scope.id.uuidString]
    }

    /// A side chat's history folder as `sideChatHistory` finds it, without checking the folder on disk.
    func sideChatFolder(_ scope: SideChatScope) -> URL {
        Self.sideChatComponents(scope).reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
    }

    func makeScratchProject(for thread: Conversation) throws -> Project {
        let id = UUID()
        let parent = root.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent("scratch", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: parent, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        guard parent.resolvingSymlinksInPath().path == parent.path else {
            throw WorkspaceError("The scratch folder must be inside this workspace.")
        }
        let folder = parent.appendingPathComponent(id.uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        return Project(id: id, path: folder.path, title: "No project", conversations: [thread],
                       selectedConversation: thread.id, createdAt: Date(), kind: .scratch)
    }

    func discardEmptyScratchFolder(_ project: Project) {
        let parent = root.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent("scratch", isDirectory: true)
        guard project.isScratch, project.path == parent.appendingPathComponent(project.id.uuidString).path else { return }
        let directory = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return }
        defer { Darwin.close(directory) }
        _ = unlinkat(directory, project.id.uuidString, AT_REMOVEDIR)
    }

    /// Where new worktrees go while Settings → Worktrees leaves the location empty.
    static func defaultWorktreesDirectory(in root: URL) -> URL {
        root.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent("worktrees", isDirectory: true)
    }

    func worktree(project: UUID, conversation: UUID, directory: String?) throws -> URL {
        let files = FileManager.default
        let worktrees: URL
        if let directory, !directory.isEmpty {
            let requested = try WorktreeDirectory.resolve(directory).resolvingSymlinksInPath()
            guard requested.path != "/" else { throw WorktreeDirectory.invalid }
            try files.createDirectory(at: requested, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            worktrees = requested.resolvingSymlinksInPath()
            guard worktrees.path != "/" else { throw WorktreeDirectory.invalid }
        } else {
            worktrees = Self.defaultWorktreesDirectory(in: root)
        }
        let parent = worktrees.appendingPathComponent(project.uuidString, isDirectory: true)
        let escaped = WorkspaceError("The project’s worktree folder must be inside the worktree location.")
        guard worktrees.resolvingSymlinksInPath().path == worktrees.path,
              parent.resolvingSymlinksInPath().path == parent.path else { throw escaped }
        try files.createDirectory(at: parent, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        guard parent.resolvingSymlinksInPath().path == parent.path else {
            throw escaped
        }
        return parent.appendingPathComponent(conversation.uuidString, isDirectory: true)
    }
}

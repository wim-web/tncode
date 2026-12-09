import Foundation

/// How an instance proves who it is, which decides its Setup section.
enum ProviderAuthKind: Equatable {
    case piSignIn
    case apiKey
    case customEndpoint
    /// Codex, Claude and GitHub Copilot sign in with their own CLI, as in T3 Code.
    case agentCLI
}

extension Provider {
    /// Settings → Providers lists, under their own headings, the agents that run on their own program, then the Pi
    /// providers added from Pi's catalog (`WorkspaceModel.piInstances`). The model picker's rail keeps the same groups.
    static let agentInstances: [Provider] = agents
    /// The Pi rows tncode listed before any Pi provider could be added. The first launch with the catalog keeps those
    /// that were set up or in use.
    static let legacyPiInstances: [Provider] = [.piCodex, .piAnthropic, .piCopilot, .openai, .anthropic, .local]

    /// The instance's name outside the Providers list, where Pi's sign-ins sit beside the agents of the same name:
    /// Pi's ChatGPT, Claude and GitHub Copilot say they run on Pi. A display name from Settings stays as typed.
    func instanceTitle(displayName: String? = nil) -> String {
        if let displayName { return displayName }
        return [.piCodex, .piAnthropic, .piCopilot, .piOpenAI].contains(self) ? String(localized: "\(label) (Pi)") : label
    }

    /// Pi's second ChatGPT sign-in, which reaches OpenAI's API instead of ChatGPT's Codex backend. ChatGPT
    /// has one entry, so Settings and the model pickers no longer offer it. A thread or default already saved
    /// with it keeps running on it.
    var isRetired: Bool { self == .piOpenAI }

    var authKind: ProviderAuthKind {
        if isAgent { return .agentCLI }
        if self == .local { return .customEndpoint }
        return piProviderID == nil ? .apiKey : .piSignIn
    }

    /// Whether Pi's API-key entry for this instance asks for only a key, which the key field takes. Amazon Bedrock,
    /// Google Vertex and others run Pi's own questions instead.
    var asksOnlyForKey: Bool {
        guard authKind == .apiKey, let id = piAPIKeyProviderID else { return false }
        return PiCatalog.current.provider(id)?.apiKey?.keyOnly ?? true
    }

    /// The account a sign-in instance uses, as T3 Code names an auth method.
    var signInMethodLabel: String {
        switch self {
        case .piAnthropic, .anthropic: "Claude"
        case .piCopilot: "GitHub Copilot"
        case .piCodex, .piOpenAI, .openai: "ChatGPT"
        default: label
        }
    }

    /// Placeholder for "Add custom model".
    var customModelPlaceholder: String {
        switch self {
        case .anthropic, .piAnthropic: "claude-opus-5-5"
        case .local: "llama3.3:70b"
        default: "model-slug"
        }
    }
}

/// Per-instance settings saved in the workspace, like T3 Code's provider instance config.
struct ProviderPreferences: Codable, Equatable {
    var enabled: Bool?
    var displayName: String?
    var accentColor: String?
    var toolPermission: ToolPermission?
    var hiddenModels: [String]?
    /// Order of shown and hidden models after the Move up/down buttons. Favorites live in
    /// `Workspace.favoriteModels`, shared with the composer's model picker, and keep the order they were starred.
    var modelOrder: [String]?
    var customModels: [String]?
    /// Custom endpoint runtime (Local OpenAI-compatible).
    var endpoint: String?
    var contextWindow: Int?
    var localTools: Bool?
    var localImages: Bool?
    /// Pi CLI arguments for this instance's sessions (`PiLaunchArguments`), as T3 Code's Pi "Launch arguments".
    var launchArgs: String?
    /// Runtime of an agent's own program, as T3 Code's provider settings: its Binary path and home folder
    /// (CODEX_HOME or CLAUDE_CONFIG_DIR). Its Launch arguments are `launchArgs`.
    var binaryPath: String?
    var homePath: String?
    /// OpenCode's "Server URL": a running OpenCode server to use instead of one tncode starts. Its "Server password"
    /// is in the Keychain (`AgentRuntime.serverPasswordAccount`).
    var serverUrl: String?
    /// Claude's "Auto-compact after": the window Claude Code compacts at, 100,000 to 1,000,000 tokens, as T3 Code's
    /// Claude `autoCompactWindow` setting. Unset leaves the choice to Claude.
    var autoCompactWindow: String?
    /// Claude's "Compact idle threads", as T3 Code's Claude `idleCompaction` setting. Unset is Use default, the mode in
    /// Settings › Providers › Advanced.
    var idleCompaction: IdleCompactionMode?

    var isEnabled: Bool { enabled ?? true }
    var hidden: Set<String> { Set(hiddenModels ?? []) }

    /// T3 Code's CLAUDE_AUTO_COMPACT_WINDOW_PATTERN: empty, or a whole number from 100,000 to 1,000,000.
    static func isAutoCompactWindow(_ text: String) -> Bool {
        let digits = text.unicodeScalars.allSatisfy { ("0"..."9").contains($0) }
        return text.isEmpty || text == "1000000" || (digits && text.count == 6 && !text.hasPrefix("0"))
    }

    /// Values a reset returns to: everything except the switch.
    var withoutCustomizations: ProviderPreferences { ProviderPreferences(enabled: enabled) }
    var isCustomized: Bool { self != withoutCustomizations }

    /// Keeps the stored form small: empty strings and lists are not saved, nor a switch in its default position.
    func normalized(enabledByDefault: Bool) -> ProviderPreferences {
        func text(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        func list(_ value: [String]?) -> [String]? { value?.isEmpty == false ? value : nil }
        var next = self
        next.enabled = (enabled ?? enabledByDefault) == enabledByDefault ? nil : enabled
        next.displayName = text(displayName)
        next.accentColor = text(accentColor)
        next.hiddenModels = list(hiddenModels)
        next.modelOrder = list(modelOrder)
        next.customModels = list(customModels)
        next.endpoint = text(endpoint)
        next.launchArgs = text(launchArgs)
        next.binaryPath = text(binaryPath)
        next.homePath = text(homePath)
        next.serverUrl = text(serverUrl)
        next.autoCompactWindow = text(autoCompactWindow)
        return next
    }
}

/// Provider status in T3 Code's terms (`getProviderSummary`, `PROVIDER_STATUS_STYLES`).
struct ProviderInstanceStatus: Equatable {
    enum Key { case disabled, ready, warning, error, neutral }

    let key: Key
    let headline: String
    let detail: String?

    var needsAttention: Bool { key == .warning || key == .error }
}

/// How an agent's own program starts, sent with `open`: Settings › Providers › Runtime.
struct AgentRuntime: Encodable, Equatable {
    var binaryPath: String?
    var launchArgs: String?
    var home: String?
    /// Claude's Auto-compact after.
    var autoCompactWindow: String? = nil
    /// Claude's Compact idle threads, resolved against the default, which answers Claude Code's resume prompt.
    var idleCompaction: String? = nil
    /// OpenCode's Server URL and, read from the Keychain when there is one, its Server password.
    var serverUrl: String? = nil
    var serverPassword: String? = nil

    /// The Keychain item of an agent's Server password, kept apart from the workspace as T3 Code keeps it on the host.
    static func serverPasswordAccount(_ provider: Provider) -> String { provider.rawValue + ".server-password" }
}

extension ProviderPreferences {
    var agentRuntime: AgentRuntime {
        AgentRuntime(binaryPath: binaryPath, launchArgs: launchArgs, home: homePath, autoCompactWindow: autoCompactWindow,
                     serverUrl: serverUrl)
    }
}

/// What agent-status.mjs found for an agent's program: T3 Code's provider status check.
struct AgentStatus: Decodable, Equatable {
    enum Auth: String, Decodable { case authenticated, unauthenticated, unknown }
    struct Model: Decodable, Equatable {
        let id: String
        let name: String
        var efforts: [String]? = nil
        var defaultEffort: String? = nil
        /// The options the agent offers for the model besides its effort.
        var options: [ModelOptionDescriptor]? = nil
        var isDefault: Bool? = nil
    }

    let provider: Provider
    let installed: Bool
    var version: String? = nil
    let auth: Auth
    var authLabel: String? = nil
    var executablePath: String? = nil
    var signInUnsetEnv: [String]? = nil
    var supportsLimits: Bool? = nil
    let models: [Model]
    var error: String? = nil

    /// The model's effort levels in tncode's names, in the order the agent listed them.
    func levels(for model: String) -> [ModelSettings.ThinkingLevel]? {
        guard let efforts = models.first(where: { $0.id == model })?.efforts else { return nil }
        let levels = efforts.compactMap(ModelSettings.ThinkingLevel.init(rawValue:))
        return levels.isEmpty ? nil : levels
    }
}

/// agent-status.mjs uses the same configured programs for status and subscription limits.
struct AgentProbeRequest: Encodable {
    enum Kind: String, Encodable { case status, limits }

    struct Agent: Encodable, Equatable {
        let provider: Provider
        var binaryPath: String?
        var launchArgs: String?
        var home: String?
        var serverUrl: String?
        var serverPassword: String?
        var displayName: String?

        enum CodingKeys: String, CodingKey { case provider, binaryPath, launchArgs, home, serverUrl, serverPassword }

        init(_ provider: Provider, runtime: AgentRuntime, displayName: String? = nil) {
            self.provider = provider
            binaryPath = runtime.binaryPath
            launchArgs = runtime.launchArgs
            home = runtime.home
            serverUrl = runtime.serverUrl
            serverPassword = runtime.serverPassword
            self.displayName = displayName
        }
    }

    let type: Kind
    let agents: [Agent]
    let cancelOnDisconnect = true
}

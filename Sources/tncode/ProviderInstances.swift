import Foundation

/// How an instance proves who it is, which decides its Setup section. Every instance runs on Pi.
enum ProviderAuthKind: Equatable {
    case piSignIn
    case apiKey
    case customEndpoint
}

extension Provider {
    /// Settings → Providers lists one instance per account kind Pi can use, in this order.
    static let instanceOrder: [Provider] = [.piCodex, .piAnthropic, .piCopilot, .openai, .anthropic, .local]

    /// Pi's second ChatGPT sign-in, which reaches OpenAI's API instead of ChatGPT's Codex backend. ChatGPT
    /// has one entry, so Settings and the model pickers no longer offer it. A thread or default already saved
    /// with it keeps running on it.
    var isRetired: Bool { self == .piOpenAI }

    var authKind: ProviderAuthKind {
        switch self {
        case .openai, .anthropic: .apiKey
        case .local: .customEndpoint
        default: .piSignIn
        }
    }

    /// The account a sign-in instance uses, as T3 Code names an auth method.
    var signInMethodLabel: String {
        switch self {
        case .piAnthropic, .anthropic: "Claude"
        case .piCopilot: "GitHub Copilot"
        default: "ChatGPT"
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

    var isEnabled: Bool { enabled ?? true }
    var hidden: Set<String> { Set(hiddenModels ?? []) }

    /// Values a reset returns to: everything except the switch.
    var withoutCustomizations: ProviderPreferences { ProviderPreferences(enabled: enabled) }
    var isCustomized: Bool { withoutCustomizations != ProviderPreferences() }

    /// Keeps the stored form small: empty strings and lists are not saved.
    var normalized: ProviderPreferences {
        func text(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        func list(_ value: [String]?) -> [String]? { value?.isEmpty == false ? value : nil }
        var next = self
        next.enabled = enabled == false ? false : nil
        next.displayName = text(displayName)
        next.accentColor = text(accentColor)
        next.hiddenModels = list(hiddenModels)
        next.modelOrder = list(modelOrder)
        next.customModels = list(customModels)
        next.endpoint = text(endpoint)
        next.launchArgs = text(launchArgs)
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

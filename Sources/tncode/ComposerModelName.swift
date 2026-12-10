import Foundation

enum ComposerModelName {
    private static let variants: Set<String> = [
        "pro", "flash", "mini", "max", "lite", "nano", "ultra", "plus", "fast", "turbo",
        "preview", "latest", "thinking", "reasoning", "build", "code", "image", "vision",
        "audio", "live", "custom", "tools", "exp", "experimental", "chat", "tts", "stt",
        "non", "transcribe"
    ]

    static func short(_ name: String, provider: Provider) -> String {
        // OpenCode appends the upstream provider after the model name.
        let end = name.range(of: " · ")?.lowerBound ?? name.endIndex
        let model = String(name[..<end])
        let unbranded = model.replacing(#/^[A-Z][\w.& -]{0,24}: (?=\S)/#, with: "")
        if let match = unbranded.prefixMatch(of: #/(?i)(Claude|GPT|Gemini|Muse|Grok)[ -]/#) {
            let family = match.1.lowercased()
            let rest = unbranded[match.range.upperBound...].trimmingCharacters(in: .whitespaces)
            let words = modelWords(rest)
            if words.contains(where: { !variants.contains($0) }) || (!words.isEmpty && family == nativeFamily(provider)) {
                let isClaudeID = unbranded.lowercased().hasPrefix("claude-")
                let label = isClaudeID || rest.contains(where: \.isWhitespace) ? rest : rest.replacing("-", with: " ")
                return label + name[end...]
            }
        }
        return unbranded != model && modelWords(unbranded).contains(where: { !variants.contains($0) })
            ? unbranded + name[end...] : name
    }

    private static func modelWords(_ name: String) -> [String] {
        name.replacing(#/\([^)]*\)/#, with: " ").lowercased()
            .split { $0.isWhitespace || $0 == "-" }
            .filter { $0.wholeMatch(of: #/v?\d+(?:\.\d+)*[a-z]?/#) == nil }
            .map(String.init)
    }

    private static func nativeFamily(_ provider: Provider) -> String? {
        if provider.isCodex { return "gpt" }
        if provider.isClaude { return "claude" }
        switch provider.piCatalogID {
        case "openai", "openai-codex": return "gpt"
        case "anthropic": return "claude"
        case "google", "google-vertex", "google-gemini-cli", "google-antigravity": return "gemini"
        case "xai": return "grok"
        case "muse": return "muse"
        default: return nil
        }
    }
}

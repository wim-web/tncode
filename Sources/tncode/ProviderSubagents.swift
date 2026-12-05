import Foundation

extension Conversation.ProviderSubagent {
    /// The reported effort by the name the pickers give it.
    var effortLabel: String? {
        effort.map { ModelSettings.ThinkingLevel(rawValue: $0.lowercased())?.label ?? $0 }
    }

    /// T3 Code's subagentThreadTitle: the task's title, else its prompt cut to 72 characters (69 and "..."), else
    /// "{parent} subagent {n}". Runs of whitespace read as one space, as T3 Code's pages show them.
    static func threadTitle(title: String?, prompt: String?, parentTitle: String, ordinal: Int) -> String {
        let clean = { (value: String?) -> String? in
            let text = (value ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return text.isEmpty ? nil : text
        }
        guard let detail = clean(title) ?? clean(prompt) else {
            return String(localized: "\(parentTitle) subagent \(ordinal)")
        }
        guard detail.utf16.count > 72 else { return detail }
        var cut = ""
        var length = 0
        for character in detail {
            let size = character.utf16.count
            if length + size > 69 { break }
            cut.append(character)
            length += size
        }
        return cut + "..."
    }
}

extension Workspace {
    /// A provider's subagent lives only as long as the agent that runs it. After a restart none of them is at work,
    /// so one still marked so is interrupted. Returns whether any changed.
    mutating func settleStaleProviderSubagents() -> Bool {
        var changed = false
        for p in projects.indices {
            for t in projects[p].conversations.indices where projects[p].conversations[t].providerSubagent?.isWorking == true {
                projects[p].conversations[t].providerSubagent?.status = .interrupted
                changed = true
            }
        }
        return changed
    }
}

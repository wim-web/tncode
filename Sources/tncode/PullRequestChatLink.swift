import AppKit

struct PullRequestChatLink: Equatable {
    let url: URL
    let reference: GitHubPullRequestReference

    init?(_ url: URL) {
        guard let reference = GitHubPullRequestReference.webLink(url.absoluteString)?.reference else { return nil }
        self.url = url
        self.reference = reference
    }

    struct Match {
        let link: PullRequestChatLink
        let range: NSRange
    }

    private static let pattern: NSRegularExpression = {
        let root = #"https://github\.com/[a-z0-9_.-]+/[a-z0-9_.-]+/pull/[0-9]+"#
        let suffix = #"(?:[/?#][^\s<>()\[\]{}"'`“”‘’]*)?"#
        let markdown = #"\[(?:\\.|[^\[\]\\\r\n])*\]\(<?("# + root + suffix + #")>?\)"#
        let raw = #"(?<![\w:/?&=@.%+\-])("# + root + suffix + #")(?![\w/])"#
        return try! NSRegularExpression(pattern: markdown + "|" + raw, options: .caseInsensitive)
    }()

    static func matches(in text: String) -> [Match] {
        guard text.range(of: "https://github.com/", options: .caseInsensitive) != nil else { return [] }
        let source = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
            let isMarkdown = match.range(at: 1).location != NSNotFound
            var range = isMarkdown ? match.range(at: 1) : match.range(at: 2)
            if !isMarkdown {
                let punctuation = CharacterSet(charactersIn: ".,;:!?")
                while range.length > 0, let scalar = UnicodeScalar(source.character(at: NSMaxRange(range) - 1)),
                      punctuation.contains(scalar) {
                    range.length -= 1
                }
            }
            guard let url = URL(string: source.substring(with: range)), let link = Self(url) else { return nil }
            return Match(link: link, range: isMarkdown ? match.range : range)
        }
    }

    /// Give raw PR URLs the same native link attribute as Markdown links, without changing selection offsets.
    static func addMissingLinks(to text: NSMutableAttributedString) {
        for match in matches(in: text.string) {
            var blocked = false
            text.enumerateAttributes(in: match.range) { attributes, _, stop in
                let intent = InlinePresentationIntent(rawValue: (attributes[.inlinePresentationIntent] as? NSNumber)?.uintValue ?? 0)
                if attributes[.link] != nil || intent.contains(.code) {
                    blocked = true
                    stop.pointee = true
                }
            }
            if !blocked { text.addAttribute(.link, value: match.link.url, range: match.range) }
        }
    }

    enum Destination: Equatable {
        case workspace, external
    }

    static func destination(editing: Bool, modifiers: NSEvent.ModifierFlags) -> Destination? {
        guard modifiers.intersection([.control, .shift]).isEmpty else { return nil }
        if modifiers.contains(.command) { return .external }
        if editing { return modifiers.contains(.option) ? .workspace : nil }
        return modifiers.contains(.option) ? nil : .workspace
    }
}

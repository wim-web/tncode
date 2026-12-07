import AppKit
import Carbon
import SwiftUI

/// The `@`, `/`, `$` or `#` word the caret is in (T3 Code composer-logic.ts `detectComposerTrigger`). Ranges count
/// UTF-16 units, like the field editor's.
struct ComposerTrigger: Equatable {
    enum Kind: Equatable {
        case path
        case slashCommand
        /// `$` or another currency sign: Pi's skills.
        case skill
        /// `#` at a word's start or after an opening bracket: the repository's pull requests.
        case pullRequest
    }

    let kind: Kind
    let query: String
    let range: NSRange

    static func detect(in text: String, cursor: Int) -> ComposerTrigger? {
        let units = Array(text.utf16)
        let cursor = max(0, min(units.count, cursor))
        var start = cursor
        while start > 0, !isWordBoundary(units[start - 1]) { start -= 1 }
        guard start < cursor else { return nil }
        let range = NSRange(location: start, length: cursor - start)
        let token = String(decoding: units[start..<cursor], as: UTF16.self)
        let slash: UInt16 = 0x2F, backslash: UInt16 = 0x5C, at: UInt16 = 0x40
        if units[start] == slash {
            // A second slash or backslash anywhere in the word makes it a path, even after the caret.
            var end = cursor
            while end < units.count, !isWordBoundary(units[end]) { end += 1 }
            guard !units[(start + 1)..<end].contains(where: { $0 == slash || $0 == backslash }) else { return nil }
            return ComposerTrigger(kind: .slashCommand, query: String(decoding: units[(start + 1)..<cursor], as: UTF16.self),
                                   range: range)
        }
        if let pullRequest = pullRequest(in: token, cursor: cursor) { return pullRequest }
        if let sign = token.unicodeScalars.first, sign.properties.generalCategory == .currencySymbol {
            let query = String(token.unicodeScalars.dropFirst())
            guard !isCurrencyAmount(query) else { return nil }
            return ComposerTrigger(kind: .skill, query: query, range: range)
        }
        guard units[start] == at else { return nil }
        return ComposerTrigger(kind: .path, query: String(decoding: units[(start + 1)..<cursor], as: UTF16.self), range: range)
    }

    private static let pullRequestPattern = try! NSRegularExpression(pattern: #"(?:^|\p{Ps})#([\p{L}\p{N}][\p{L}\p{N}_-]*)?$"#)
    private static let currencyAmount = try! NSRegularExpression(
        pattern: #"^\.?[0-9][0-9,._]*(?:[kKmMbBtT]|[eE][0-9]+)?[.,;:!?)]*$"#)

    /// composerTrigger.ts `detectComposerPullRequestTrigger`.
    private static func pullRequest(in token: String, cursor: Int) -> ComposerTrigger? {
        if let first = token.unicodeScalars.first, first == "@" || first.properties.generalCategory == .currencySymbol {
            return nil
        }
        let ns = token as NSString
        guard let match = pullRequestPattern.firstMatch(in: token, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        let group = match.range(at: 1)
        let query = group.location == NSNotFound ? "" : ns.substring(with: group)
        let length = (query as NSString).length
        return ComposerTrigger(kind: .pullRequest, query: query,
                               range: NSRange(location: cursor - length - 1, length: length + 1))
    }

    /// composerTrigger.ts `isCurrencyAmountQuery`: `$5` or `$1.2k` is money, not a skill.
    private static func isCurrencyAmount(_ query: String) -> Bool {
        currencyAmount.firstMatch(in: query, range: NSRange(location: 0, length: (query as NSString).length)) != nil
    }

    /// JavaScript whitespace and the field editor's inline thread attachment.
    private static func isWordBoundary(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF, 0xFFFC:
            return true
        default:
            return false
        }
    }

    /// Same word at the same place: typing on in it keeps its menu, as T3's useComposerTriggerState compares.
    func isSameWord(as other: ComposerTrigger?) -> Bool {
        guard let other else { return false }
        return kind == other.kind && range.location == other.range.location
    }

    /// The `@` word `word` names, run on to the caret past spaces, as thread titles have them: `@fix login`. Nil
    /// once its `@` is gone, or when the text up to the caret crosses a line break or an inline attachment.
    static func phrase(continuing word: ComposerTrigger, in text: String, cursor: Int) -> ComposerTrigger? {
        guard word.kind == .path else { return nil }
        let units = Array(text.utf16)
        let start = word.range.location
        guard start < cursor, cursor <= units.count, units[start] == 0x40,
              start == 0 || isWordBoundary(units[start - 1]) else { return nil }
        let query = units[(start + 1)..<cursor]
        guard !query.contains(where: endsPhrase) else { return nil }
        return ComposerTrigger(kind: .path, query: String(decoding: query, as: UTF16.self),
                               range: NSRange(location: start, length: cursor - start))
    }

    private static func endsPhrase(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x0A...0x0D, 0x2028, 0x2029, 0xFFFC: true
        default: false
        }
    }
}

enum ComposerSlashCommand: String, CaseIterable {
    case model, side, btw, clear
}

/// A skill of Pi, Claude or Codex in the `$` and `/` menus. Its source decides the badge T3 Code shows beside it.
struct ComposerSkill: Equatable {
    enum Source { case app, repo, project, personal, system, other }

    let name: String
    let description: String?
    let scope: String?
    /// The skill's SKILL.md, when the agent says where it is.
    let path: String?

    init?(_ command: PiCommand) {
        guard let name = command.skillName, !name.isEmpty else { return nil }
        self.name = name
        description = command.description
        scope = command.scope
        path = command.path
    }

    /// providerSkills.ts `resolveProviderSkillSourceKind`, with Pi's scopes: a Codex plugin's skill is an app's, and
    /// the scope tells the rest.
    var source: Source {
        if let path, path.contains("/.codex/plugins/") || path.contains("/.agents/plugins/") {
            return .app
        }
        return switch scope?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "repo", "repository": .repo
        case "project", "workspace", "local": .project
        case "user", "personal", "global": .personal
        case "system": .system
        default: .other
        }
    }

    func badge(withSkillSuffix suffix: Bool) -> String {
        switch source {
        case .app: suffix ? String(localized: "App Skill") : String(localized: "App")
        case .repo: suffix ? String(localized: "Repo Skill") : String(localized: "Repo")
        case .project: suffix ? String(localized: "Project Skill") : String(localized: "skill.source.project", defaultValue: "Project")
        case .personal: suffix ? String(localized: "Personal Skill") : String(localized: "Personal")
        case .system: suffix ? String(localized: "System Skill") : String(localized: "System")
        case .other: suffix ? String(localized: "Provider Skill") : String(localized: "Provider")
        }
    }

    var badgeIcon: LucideGlyph {
        switch source {
        case .app: .blocks
        case .repo, .project: .folder
        case .personal: .userRound
        case .system: .settings
        case .other: .package
        }
    }

    /// providerSkillSearch.ts `scoreProviderSkill`; the display name is the name.
    func score(_ query: String) -> Int? {
        let name = name.lowercased()
        return [
            SearchScore.match(name, query, exact: 0, prefix: 2, boundary: 4, includes: 6, fuzzy: 100, markers: ["-", "_", "/"]),
            SearchScore.match(name, query, exact: 1, prefix: 3, boundary: 5, includes: 7, fuzzy: 110),
            SearchScore.match(description?.lowercased() ?? "", query, exact: 30, prefix: 32, boundary: 34, includes: 36),
            SearchScore.match(scope?.lowercased() ?? "", query, exact: 40, prefix: 42, includes: 44),
        ].compactMap { $0 }.min()
    }
}

/// Another thread the `@` menu offers (composerThreadItems.ts). Choosing it inserts a Markdown link to the thread,
/// like the one Copy Link puts on the clipboard.
struct ComposerThreadMention: Equatable {
    let id: UUID
    let projectID: UUID
    let title: String
    let lastActive: Date?

    static func text(title: String, link: String) -> String {
        let title = title.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        return "[\(title)](\(link))"
    }

    struct Link {
        let range: Range<String.Index>
        let title: String
        let destination: URL
    }

    static func links(in text: String) -> [Link] {
        guard text.contains("://thread/") else { return [] }
        let pattern = #/\[((?:\\[\\\[\]]|[^\[\]\\])+)\]\(([A-Za-z][A-Za-z0-9+.\-]*:\/\/thread\/[^\s)]+)\)/#
        return text.matches(of: pattern).compactMap { match -> Link? in
            let destination = String(match.output.2)
            guard ThreadLink(text: destination) != nil, let url = URL(string: destination) else { return nil }
            let title = match.output.1.replacing(#/\\([\\\[\]])/#) { String($0.output.1) }
            return Link(range: match.range, title: String(title), destination: url)
        }
    }
}

/// A pull request the `#` menu offers.
struct ComposerPullRequest: Equatable {
    let number: Int
    let title: String
    let url: URL
    let state: String
    let isDraft: Bool

    /// The text it inserts: a Markdown link naming the number and title, so Pi can read it with `gh`.
    var mention: String {
        let title = title.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
        return "[#\(number) \(title)](\(url.absoluteString))"
    }

    var stateLabel: String { GitHubItemState.label(state, isDraft: isDraft) }
}

/// Where the `#` menu reads pull requests, or why it cannot.
enum ComposerPullRequestSource {
    case unavailable
    case repository(key: String, search: @MainActor (String) async throws -> [ComposerPullRequest])
}

struct ComposerCommandItem: Identifiable, Equatable {
    enum Kind: Equatable {
        case path(String, isDirectory: Bool)
        case command(ComposerSlashCommand)
        /// One of Pi's commands: /compact, an extension's command or a prompt template.
        case piCommand(PiCommand)
        case skill(ComposerSkill, inSlashMenu: Bool)
        case thread(ComposerThreadMention)
        case pullRequest(ComposerPullRequest)
    }

    let id: String
    let kind: Kind
    let label: String
    let description: String

    static func path(_ entry: WorkspaceFileSearch.Entry) -> ComposerCommandItem {
        let path = entry.path.precomposedStringWithCanonicalMapping
        let slash = path.lastIndex(of: "/")
        return ComposerCommandItem(id: "path:\(entry.isDirectory ? "directory" : "file"):\(entry.path)",
                                   kind: .path(entry.path, isDirectory: entry.isDirectory),
                                   label: slash.map { String(path[path.index(after: $0)...]) } ?? path,
                                   description: slash.map { String(path[..<$0]) } ?? "")
    }

    static func skill(_ skill: ComposerSkill, inSlashMenu: Bool) -> ComposerCommandItem {
        let fallback = inSlashMenu ? "" : String(localized: "Run provider skill")
        return ComposerCommandItem(id: "skill:\(skill.name)", kind: .skill(skill, inSlashMenu: inSlashMenu),
                                   label: skill.name,
                                   description: skill.description ?? skill.scope.map { String(localized: "\($0) skill") } ?? fallback)
    }

    static func pullRequest(_ pullRequest: ComposerPullRequest) -> ComposerCommandItem {
        ComposerCommandItem(id: "pull-request:\(pullRequest.url.absoluteString)", kind: .pullRequest(pullRequest),
                            label: "#\(pullRequest.number)", description: pullRequest.title)
    }

    /// The `/` menu (useComposerMenuItems.ts, composerSlashCommandSearch.ts): `/model`; `/side` and `/btw` once the
    /// thread can have side chats; `/clear` once it has messages; Pi's commands; then Pi's skills as `/skill:`.
    /// Away from the start of the message only `/model` and the skills work.
    static func commands(matching query: String, atPromptStart: Bool, sideChat: ComposerSideChatAvailability,
                         canClear: Bool = false, piCommands: [PiCommand] = []) -> [ComposerCommandItem] {
        var items = [ComposerCommandItem(id: "slash:model", kind: .command(.model), label: "/model",
                                         description: String(localized: "Switch response model for this thread"))]
        if sideChat.available {
            items.append(ComposerCommandItem(
                id: "slash:side", kind: .command(.side), label: "/side",
                description: sideChat.disabledReason ?? String(localized: "Ask a side question in a new side chat")))
            items.append(ComposerCommandItem(
                id: "slash:btw", kind: .command(.btw), label: "/btw",
                description: sideChat.disabledReason ?? String(localized: "Same as /side")))
        }
        if canClear {
            items.append(ComposerCommandItem(id: "slash:clear", kind: .command(.clear), label: "/clear",
                                             description: String(localized: "Start a fresh session; earlier messages stay visible")))
        }
        let skills = Self.skills(in: piCommands)
        let skillNames = Set(skills.map { $0.name.lowercased() })
        for command in piCommands where command.source != .skill && !skillNames.contains(command.name.lowercased()) {
            let description = command.source == .builtin && command.name == "compact"
                ? String(localized: "Summarize the conversation and reduce context usage")
                : command.description ?? String(localized: "Run provider command")
            items.append(ComposerCommandItem(id: "pi:\(command.source.rawValue):\(command.name)", kind: .piCommand(command),
                                             label: "/\(command.name)", description: description))
        }
        items += skills.map { skill($0, inSlashMenu: true) }
        if !atPromptStart {
            items = items.filter {
                switch $0.kind {
                case .skill, .command(.model): true
                default: false
                }
            }
        }
        var normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized = String(normalized.drop(while: { $0 == "/" })).lowercased()
        guard !normalized.isEmpty else { return items }
        return items.compactMap { item -> (item: ComposerCommandItem, score: Int, tie: String)? in
            switch item.kind {
            case .skill(let skill, _):
                let tie = "2\u{0}\(skill.name)"
                if normalized == "skill" { return (item, 0, tie) }
                let skillQuery = normalized.hasPrefix("skill:") ? String(normalized.dropFirst("skill:".count)) : normalized
                if let score = skillQuery.isEmpty ? 0 : skill.score(skillQuery) { return (item, score, tie) }
                return "skill".hasPrefix(normalized) ? (item, Int.max, tie) : nil
            case .command(let command):
                return commandScore(command.rawValue, item.description, normalized).map { (item, $0, "0\u{0}\(command.rawValue)") }
            case .piCommand(let command):
                return commandScore(command.name.lowercased(), item.description, normalized)
                    .map { (item, $0, "1\u{0}\(command.name)") }
            default:
                return nil
            }
        }
        .sorted { $0.score != $1.score ? $0.score < $1.score : $0.tie < $1.tie }
        .map(\.item)
    }

    private static func commandScore(_ name: String, _ description: String, _ query: String) -> Int? {
        [
            SearchScore.match(name, query, exact: 0, prefix: 2, boundary: 4, includes: 6, fuzzy: 100, markers: ["-", "_", "/"]),
            SearchScore.match(description.lowercased(), query, exact: 20, prefix: 22, boundary: 24, includes: 26)
        ].compactMap { $0 }.min()
    }

    /// Pi's skills once each, as providerSkills.ts `dedupeProviderSkillsByName` keeps the first.
    static func skills(in commands: [PiCommand]) -> [ComposerSkill] {
        var seen = Set<String>()
        return commands.compactMap(ComposerSkill.init).filter { seen.insert($0.name.lowercased()).inserted }
    }

    /// The `$` menu (providerSkillSearch.ts `searchProviderSkills`).
    static func skills(matching query: String, piCommands: [PiCommand]) -> [ComposerCommandItem] {
        let skills = skills(in: piCommands)
        let normalized = String(query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().unicodeScalars
            .drop { $0.properties.generalCategory == .currencySymbol })
        guard !normalized.isEmpty else { return skills.map { skill($0, inSlashMenu: false) } }
        return skills.compactMap { skill in skill.score(normalized).map { (skill, $0) } }
            .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : "\($0.0.name.lowercased())\u{0}\($0.0.name)" < "\($1.0.name.lowercased())\u{0}\($1.0.name)" }
            .map { skill($0.0, inSlashMenu: false) }
    }

    /// The threads an `@` word names (composerThreadItems.ts): none for a bare `@`, at most five, best match
    /// first and the most recent among equals. Last come titles that spell each word in order from pieces, as a
    /// Japanese query leaves out the title's particles: `スレッド検索` finds 「スレッドを検索する」.
    static func threads(matching query: String, in candidates: [ComposerThreadMention]) -> [ComposerCommandItem] {
        let fold = { (text: String) in text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
        let phrase = fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !phrase.isEmpty else { return [] }
        let words = phrase.split(whereSeparator: \.isWhitespace).map(String.init)
        let wordCharacters = words.map(Array.init)
        return candidates.compactMap { thread -> (ComposerThreadMention, Int)? in
            let title = fold(thread.title)
            let rank: Int
            if title == phrase { rank = 0 }
            else if title.hasPrefix(phrase) { rank = 1 }
            else if title.range(of: phrase).map({ $0.lowerBound == title.startIndex || title[title.index(before: $0.lowerBound)].isWhitespace }) == true { rank = 2 }
            else if title.contains(phrase) { rank = 3 }
            else if words.allSatisfy(title.contains) { rank = 4 }
            else if wordCharacters.allSatisfy({ spells($0, in: title) }) { rank = 5 }
            else { return nil }
            return (thread, rank)
        }
        .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : ($0.0.lastActive ?? .distantPast) > ($1.0.lastActive ?? .distantPast) }
        .prefix(5)
        .map { thread, _ in
            ComposerCommandItem(id: "thread:\(thread.id)", kind: .thread(thread), label: thread.title,
                                description: String(localized: "thread.searchResult", defaultValue: "Thread"))
        }
    }

    /// Whether the folded title `text` holds `word` in order as pieces of two or more characters or single ideographs, with
    /// anything between them. The last piece may be any one character, the start of the next piece being typed.
    /// A lone kana or letter elsewhere matches nearly every title, so `src` does not find "search".
    private static func spells(_ word: [Character], in text: String) -> Bool {
        guard !word.isEmpty else { return true }
        // Most titles do not hold the word's characters in order at all.
        var matched = 0
        for character in text where matched < word.count && character == word[matched] { matched += 1 }
        guard matched == word.count else { return false }
        let title = Array(text)
        let m = word.count, n = title.count
        // From the word's end back: whether word[i...] fits in title[j...] between pieces (`between`), right after
        // a piece's first character (`afterOne`), or further into a piece (`afterMore`).
        var afterOne = [Bool](repeating: true, count: n + 1), afterMore = afterOne
        var between = [Bool](repeating: false, count: n + 1), one = between, more = between
        for i in stride(from: m - 1, through: 0, by: -1) {
            between[n] = false
            for j in stride(from: n - 1, through: 0, by: -1) {
                between[j] = between[j + 1] || (word[i] == title[j] && afterOne[j + 1])
            }
            if i == 0 { break }
            let ideograph = word[i - 1].unicodeScalars.first?.properties.isIdeographic == true
            for j in 0...n {
                let continues = j < n && word[i] == title[j] && afterMore[j + 1]
                more[j] = between[j] || continues
                one[j] = (ideograph && between[j]) || continues
            }
            swap(&afterOne, &one)
            swap(&afterMore, &more)
        }
        return between[0]
    }
}

struct ComposerSideChatAvailability: Equatable {
    var available = false
    var disabledReason: String?
}

/// T3 Code's searchRanking.ts `scoreQueryMatch`; lower is better. Value and query are lowercased.
enum SearchScore {
    static func match(_ value: String, _ query: String, exact: Int, prefix: Int? = nil, boundary: Int? = nil,
                      includes: Int? = nil, fuzzy: Int? = nil,
                      markers: [String] = [" ", "-", "_", "/"]) -> Int? {
        let value = Array(value), query = Array(query)
        guard !value.isEmpty, !query.isEmpty else { return nil }
        let penalty = min(64, max(0, value.count - query.count))
        if value == query { return exact }
        if let prefix, value.starts(with: query) { return prefix + penalty }
        if let boundary {
            let indexes = markers.compactMap { marker in
                index(of: Array(marker) + query, in: value).map { $0 + marker.count }
            }
            if let index = indexes.min() { return boundary + index * 2 + penalty }
        }
        if let includes, let index = index(of: query, in: value) { return includes + index * 2 + penalty }
        if let fuzzy, let score = subsequence(query, in: value) { return fuzzy + score }
        return nil
    }

    private static func index(of needle: [Character], in haystack: [Character]) -> Int? {
        guard needle.count <= haystack.count else { return nil }
        return (0...(haystack.count - needle.count)).first { haystack[$0..<($0 + needle.count)].elementsEqual(needle) }
    }

    private static func subsequence(_ query: [Character], in value: [Character]) -> Int? {
        var queryIndex = 0, first = -1, previous = -1, gaps = 0
        for (index, character) in value.enumerated() where character == query[queryIndex] {
            if first == -1 { first = index }
            if previous != -1 { gaps += index - previous - 1 }
            previous = index
            queryIndex += 1
            if queryIndex == query.count {
                let span = index - first + 1 - query.count
                return first * 2 + gaps * 3 + span + min(64, value.count - query.count)
            }
        }
        return nil
    }
}

/// The suggestions above the composer while the caret is in an `@`, `/`, `$` or `#` word (T3 Code's
/// ComposerCommandMenu and its state in ChatComposer.tsx). The composer's field reports its text and caret here and
/// hands it the keys that drive the list.
@MainActor
final class ComposerCommandMenu: ObservableObject {
    init() {
        countChanges(as: "ComposerCommandMenu change")
    }

    struct Context {
        var location: WorkspaceFilesLocation?
        var sideChat = ComposerSideChatAvailability()
        var canChooseModel = false
        var openModelPicker: () -> Void = {}
        /// Pi's commands and skills for the thread's folder.
        var piCommands: [PiCommand] = []
        /// `/clear`: the thread has messages and nothing waits on the user.
        var canClear = false
        var armFreshSession: () -> Void = {}
        var threads: [ComposerThreadMention] = []
        /// The link text for a thread, or nil when it cannot have one.
        var mentionThread: (ComposerThreadMention) -> String? = { _ in nil }
        var pullRequests: ComposerPullRequestSource = .unavailable
    }

    /// What the `#` menu found for its query, or why it found nothing.
    private enum PullRequestResult {
        case found([ComposerPullRequest])
        case failed
    }

    @Published private(set) var trigger: ComposerTrigger?
    @Published private(set) var items: [ComposerCommandItem] = []
    @Published private(set) var isLoading = false
    @Published private var highlight: (id: String, searchKey: String)?
    @Published private var pullRequestResults: [String: PullRequestResult] = [:]

    /// Set by the field on every view update. An open menu picks up changed commands after that update.
    var context = Context() {
        didSet {
            guard trigger != nil, context.piCommands != oldValue.piCommands || context.canClear != oldValue.canClear else { return }
            DispatchQueue.main.async { [weak self] in self?.refreshItems() }
        }
    }
    weak var field: ComposerTextField.Field?
    private var pullRequestTask: Task<Void, Never>?
    private var pendingPullRequests: String?
    private static let pullRequestDelay: Duration = .milliseconds(180)
    private static let pullRequestLimit = 12

    private var text = ""
    /// The word Escape closed, which stays closed while the caret is in it.
    private var dismissed: ComposerTrigger?
    private var searchTask: Task<Void, Never>?
    /// Where and for what the running search looks.
    private var pendingSearch: (location: WorkspaceFilesLocation, query: String)?
    /// The latest file search: where and for what it ran, and what it found.
    private var searched: (location: WorkspaceFilesLocation, query: String, entries: [WorkspaceFileSearch.Entry])?
    private static let searchDelay: Duration = .milliseconds(120)

    var isOpen: Bool { trigger != nil }

    private var searchKey: String? {
        trigger.map { "\($0.kind):\($0.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())" }
    }

    /// The highlighted row, else the first, as composerMenuHighlight.ts resolves it.
    var activeID: String? {
        if let highlight, highlight.searchKey == searchKey, items.contains(where: { $0.id == highlight.id }) {
            return highlight.id
        }
        return items.first?.id
    }

    /// Called with the field editor's text and selection after every edit or caret move, except while an input
    /// method composes text: the menu goes on with the word as committed, so kana awaiting conversion do not close
    /// a thread phrase.
    func update(text newText: String, selection: NSRange) {
        let edited = newText != text
        text = newText
        let candidate = selection.length == 0 ? word(in: newText, cursor: selection.location) : nil
        let next: ComposerTrigger?
        if edited {
            // An edit opens the menu unless Escape closed this word.
            if candidate?.isSameWord(as: dismissed) == true {
                next = nil
            } else {
                dismissed = nil
                next = candidate
            }
        } else {
            // A caret move only keeps the open menu or closes it.
            if candidate?.isSameWord(as: dismissed) != true { dismissed = nil }
            next = candidate?.isSameWord(as: trigger) == true ? candidate : nil
        }
        setTrigger(next)
    }

    /// The word at the caret, or else the open `@` word run on past spaces while a thread title still matches it.
    /// Only an open menu runs on, so a later phrase that happens to match a title opens nothing.
    private func word(in text: String, cursor: Int) -> ComposerTrigger? {
        if let word = ComposerTrigger.detect(in: text, cursor: cursor) { return word }
        guard let trigger, let phrase = ComposerTrigger.phrase(continuing: trigger, in: text, cursor: cursor),
              !ComposerCommandItem.threads(matching: phrase.query, in: context.threads).isEmpty else { return nil }
        return phrase
    }

    /// The text was replaced from outside the field: another thread's draft, a restored stash, a sent message.
    func reset(text newText: String) {
        text = newText
        dismissed = nil
        setTrigger(nil)
    }

    func dismiss() {
        dismissed = trigger
        setTrigger(nil)
    }

    func hover(_ id: String) {
        guard let searchKey, activeID != id else { return }
        highlight = (id, searchKey)
    }

    /// Up, Down, Return, Tab and Escape while the menu is open (composerCommandKey.ts).
    func handleKey(_ event: NSEvent) -> Bool {
        guard trigger != nil else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch Int(event.keyCode) {
        case kVK_Escape:
            dismiss()
            return true
        case kVK_DownArrow, kVK_UpArrow:
            guard modifiers.isEmpty, !items.isEmpty, let searchKey else { return false }
            let index = items.firstIndex { $0.id == activeID }
            let offset = Int(event.keyCode) == kVK_DownArrow ? 1 : -1
            let start = index ?? (offset == 1 ? -1 : 0)
            highlight = (items[(start + offset + items.count) % items.count].id, searchKey)
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab:
            guard modifiers.isEmpty, let item = items.first(where: { $0.id == activeID }) else { return false }
            if !event.isARepeat { select(item) }
            return true
        default:
            return false
        }
    }

    func select(_ item: ComposerCommandItem) {
        guard let trigger, let editor = editor(), !editor.hasMarkedText(),
              let current = word(in: editor.string, cursor: editor.selectedRange().location),
              current == trigger, editor.selectedRange().length == 0 else { return }
        switch item.kind {
        case .path(let path, _):
            // A row left from the previous search names a file the current word may not.
            guard let searched, searched.location == context.location,
                  searched.query == Self.searchQuery(trigger.query) else { return }
            replace(trigger.range, with: WorkspaceFileMention.serialize(path) + " ", in: editor)
        case .command(.model):
            guard replace(trigger.range, with: "", in: editor), context.canChooseModel else { return }
            context.openModelPicker()
        case .command(.clear):
            guard context.canClear, replace(trigger.range, with: "", in: editor) else { return }
            context.armFreshSession()
        case .command(let command):
            guard context.sideChat.disabledReason == nil else { return }
            replace(trigger.range, with: "/\(command.rawValue) ", in: editor)
        case .piCommand(let command):
            replace(trigger.range, with: "/\(command.name) ", in: editor)
        case .skill(let skill, _):
            replace(trigger.range, with: "$\(skill.name) ", in: editor)
        case .thread(let thread):
            guard let mention = context.mentionThread(thread) else { return }
            replace(trigger.range, with: mention + " ", in: editor)
        case .pullRequest(let pullRequest):
            // Only a row the current word still lists.
            guard trigger.kind == .pullRequest, items.contains(item) else { return }
            replace(trigger.range, with: pullRequest.mention + " ", in: editor)
        }
        highlight = nil
    }

    /// The `#` menu's text when it lists nothing (useComposerMenuItems.ts `emptyState`).
    var emptyText: String {
        switch trigger?.kind {
        case .path?:
            return isLoading ? String(localized: "Searching workspace files...") : String(localized: "No matching files or folders.")
        case .skill?:
            return String(localized: "No skills found. Try / to browse provider commands.")
        case .pullRequest?:
            if isLoading { return String(localized: "Finding pull request...") }
            guard case .repository(let key, _) = context.pullRequests else {
                return String(localized: "Pull requests are not available for this project.")
            }
            if case .failed? = pullRequestResults[Self.pullRequestKey(key, trigger?.query ?? "")] {
                return String(localized: "Pull requests could not be read for this project.")
            }
            let query = trigger?.query ?? ""
            return query.isEmpty ? String(localized: "No pull requests found in this repository.")
                : String(localized: "No pull request matches \(query).")
        case .slashCommand?, nil:
            return String(localized: "No matching command.")
        }
    }

    private func editor() -> ComposerTextField.Editor? {
        guard let field, let window = field.window else { return nil }
        if field.currentEditor() == nil { window.makeFirstResponder(field) }
        return field.currentEditor() as? ComposerTextField.Editor
    }

    /// Replaces the word through the field editor, so Undo restores it. A replacement that ends in a space takes
    /// the space already after the word instead of adding a second one.
    @discardableResult
    private func replace(_ range: NSRange, with replacement: String, in editor: ComposerTextField.Editor) -> Bool {
        let string = editor.string as NSString
        guard NSMaxRange(range) <= string.length else { return false }
        var range = range
        if replacement.hasSuffix(" "), NSMaxRange(range) < string.length,
           string.character(at: NSMaxRange(range)) == 0x20 {
            range.length += 1
        }
        return editor.replaceCommand(in: range, with: replacement)
    }

    private func setTrigger(_ next: ComposerTrigger?) {
        if trigger != next { trigger = next }
        refreshItems()
    }

    private static func searchQuery(_ query: String) -> String {
        String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(WorkspaceFileSearch.queryLimit))
    }

    private func show(_ next: [ComposerCommandItem], loading: Bool = false) {
        if items != next { items = next }
        if isLoading != loading { isLoading = loading }
    }

    private func refreshItems() {
        guard let trigger else {
            cancelSearch()
            cancelPullRequests()
            show([])
            if highlight != nil { highlight = nil }
            // The next `#` reads the repository again.
            if !pullRequestResults.isEmpty { pullRequestResults = [:] }
            return
        }
        if trigger.kind != .pullRequest { cancelPullRequests() }
        if trigger.kind != .path { cancelSearch() }
        switch trigger.kind {
        case .slashCommand:
            show(ComposerCommandItem.commands(matching: trigger.query, atPromptStart: trigger.range.location == 0,
                                              sideChat: context.sideChat, canClear: context.canClear,
                                              piCommands: context.piCommands))
        case .skill:
            show(ComposerCommandItem.skills(matching: trigger.query, piCommands: context.piCommands))
        case .pullRequest:
            refreshPullRequests(trigger.query)
        case .path:
            let query = Self.searchQuery(trigger.query)
            let threads = ComposerCommandItem.threads(matching: trigger.query, in: context.threads)
            // A phrase run on past a space names a thread, not a file.
            guard let location = context.location, !trigger.query.contains(where: \.isWhitespace) else {
                cancelSearch()
                show(threads)
                return
            }
            if let searched, searched.location == location {
                // Rows from the last search stay while the next one runs, as T3's list does.
                let next = threads + searched.entries.map(ComposerCommandItem.path)
                if items != next { items = next }
                if searched.query == query {
                    cancelSearch()
                    if isLoading { isLoading = false }
                    return
                }
            } else if items != threads {
                items = threads
            }
            if !isLoading { isLoading = true }
            if let pendingSearch, pendingSearch.location == location, pendingSearch.query == query { return }
            cancelSearch()
            pendingSearch = (location, query)
            searchTask = Task { [weak self] in
                try? await Task.sleep(for: Self.searchDelay)
                guard !Task.isCancelled else { return }
                // A folder that cannot be listed offers nothing, as an unreadable workspace does in T3 Code.
                let entries = (try? await WorkspaceFileSearch.entries(at: location, matching: query)) ?? []
                guard !Task.isCancelled, let self else { return }
                self.searched = (location, query, entries)
                self.searchTask = nil
                self.pendingSearch = nil
                self.refreshItems()
            }
        }
    }

    private func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        pendingSearch = nil
    }

    private static func pullRequestKey(_ repository: String, _ query: String) -> String { "\(repository)\u{0}\(query)" }

    /// The `#` menu reads the repository's pull requests through the GitHub CLI after a short pause in typing, and
    /// keeps what it found for each query while the menu is in use.
    private func refreshPullRequests(_ query: String) {
        guard case .repository(let repository, let search) = context.pullRequests else {
            cancelPullRequests()
            show([])
            return
        }
        let key = Self.pullRequestKey(repository, query)
        if let result = pullRequestResults[key] {
            cancelPullRequests()
            if case .found(let found) = result { show(found.map(ComposerCommandItem.pullRequest)) } else { show([]) }
            return
        }
        show([], loading: true)
        guard pendingPullRequests != key else { return }
        cancelPullRequests()
        pendingPullRequests = key
        pullRequestTask = Task { [weak self] in
            if !query.isEmpty { try? await Task.sleep(for: Self.pullRequestDelay) }
            guard !Task.isCancelled else { return }
            let result: PullRequestResult
            do { result = .found(Array(try await search(query).prefix(Self.pullRequestLimit))) }
            catch { result = .failed }
            guard !Task.isCancelled, let self else { return }
            self.pullRequestResults[key] = result
            self.pullRequestTask = nil
            self.pendingPullRequests = nil
            self.refreshItems()
        }
    }

    private func cancelPullRequests() {
        pullRequestTask?.cancel()
        pullRequestTask = nil
        pendingPullRequests = nil
    }
}

/// The open menu: an attached surface above the composer, like the stash, listing at most 288pt of rows, or less
/// when the window leaves less room above the composer.
struct ComposerCommandMenuView: View {
    @ObservedObject var menu: ComposerCommandMenu
    var maxHeight: CGFloat = .infinity
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.t3Typography) private var typography

    private static let rowHeight: CGFloat = 28
    private static let listPadding: CGFloat = 8
    private static let maxListHeight: CGFloat = 288

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerCommandMenuView.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Group {
            if menu.items.isEmpty {
                Text(menu.emptyText)
                    .t3Font(size: 12)
                    .foregroundStyle(palette.secondaryLabel)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                    .padding(.bottom, 28)
                    .accessibilityIdentifier("composer-command-menu-empty")
            } else {
                list(palette)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(listLabel)
            }
        }
        .modifier(ComposerShoulderSurface())
        // The active row's cut-off description, shown whole above it (T3's TooltipPopup).
        .overlayPreferenceValue(ComposerMenuTooltipKey.self) { tooltip in
            if let tooltip {
                GeometryReader { proxy in
                    let rect = proxy[tooltip.anchor]
                    let width = ComposerMenuTooltip.width(of: tooltip.text, limit: proxy.size.width - 16,
                                                              typography: typography)
                    // Centered over the description, kept inside the menu.
                    let half = width / 2
                    let x = min(max(rect.midX, half + 8), max(half + 8, proxy.size.width - half - 8))
                    Color.clear.frame(width: 1, height: 1)
                        .overlay(alignment: .bottom) {
                            ComposerMenuTooltip(text: tooltip.text, width: width)
                                .fixedSize()
                                .offset(y: -4)
                        }
                        .position(x: x, y: rect.minY)
                }
                .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-command-menu")
    }

    private var listLabel: Text {
        switch menu.trigger?.kind {
        case .path?: Text("Files and folders")
        case .pullRequest?: Text("Pull requests")
        case .skill?: Text("Skills")
        case .slashCommand?, nil: Text("Commands")
        }
    }

    private func list(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("ComposerCommandMenuView.list")
        let height = CGFloat(menu.items.count) * Self.rowHeight + Self.listPadding * 2
        let limit = max(Self.rowHeight + Self.listPadding * 2, min(Self.maxListHeight, maxHeight))
        let active = menu.activeID
        let kind = menu.trigger?.kind
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(menu.items) { item in
                        row(item, active: item.id == active, trigger: kind, palette: palette).id(item.id)
                    }
                }
                .padding(Self.listPadding)
            }
            .scrollIndicators(height > limit ? .automatic : .never)
            .frame(height: min(height, limit))
            .onChange(of: active) { _, id in
                if let id { reader.scrollTo(id) }
            }
        }
    }

    private func row(_ item: ComposerCommandItem, active: Bool, trigger: ComposerTrigger.Kind?,
                     palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("ComposerCommandMenuView.row")
        return Button { menu.select(item) } label: {
            HStack(spacing: 8) {
                icon(item, palette: palette)
                ComposerCommandRowLayout {
                    label(item, palette: palette)
                        .t3Font(size: 12, weight: .medium)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    ComposerCommandDescription(text: item.description, active: active, color: palette.secondaryLabel)
                    if case .skill(let skill, let inSlashMenu) = item.kind {
                        ComposerSkillBadge(skill: skill, suffix: !inSlashMenu, palette: palette)
                    }
                }
            }
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
            .background(active ? palette.accentFill : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if $0 { menu.hover(item.id) } }
        .accessibilityLabel(Text(verbatim: accessibilityText(item)))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("composer-command-item-\(item.id)")
    }

    @ViewBuilder
    private func icon(_ item: ComposerCommandItem, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("ComposerCommandMenuView.icon")
        switch item.kind {
        case .path(let path, let isDirectory):
            FileEntryIcon(path: path, kind: isDirectory ? .folder : .file, size: 16)
                .frame(width: 16, height: 16)
        case .thread:
            LucideIcon(.messagesSquare, size: 16)
                .foregroundStyle(palette.secondaryLabel)
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
        case .pullRequest(let pullRequest):
            let state = ComposerPullRequestState(pullRequest)
            LucideIcon(state.icon, size: 16)
                .foregroundStyle(state.color(dark: palette.isDark))
                .frame(width: 16, height: 16)
                .accessibilityHidden(true)
        default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func label(_ item: ComposerCommandItem, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("ComposerCommandMenuView.label")
        if case .skill(let skill, true) = item.kind {
            Text("\(Text(verbatim: "/skill:").foregroundStyle(palette.secondaryLabel))\(Text(verbatim: skill.name))")
        } else {
            Text(verbatim: item.label)
        }
    }

    private func accessibilityText(_ item: ComposerCommandItem) -> String {
        var parts = [item.label]
        if case .pullRequest(let pullRequest) = item.kind { parts.append(pullRequest.stateLabel) }
        if !item.description.isEmpty { parts.append(item.description) }
        if case .skill(let skill, let inSlashMenu) = item.kind { parts.append(skill.badge(withSkillSuffix: !inSlashMenu)) }
        return parts.joined(separator: ", ")
    }
}

/// pullRequestIcons.ts `PULL_REQUEST_STATE_PRESENTATION`.
private struct ComposerPullRequestState {
    enum Kind { case open, draft, closed, merged }
    let kind: Kind

    init(_ pullRequest: ComposerPullRequest) {
        switch pullRequest.state.uppercased() {
        case "MERGED": kind = .merged
        case "CLOSED": kind = .closed
        default: kind = pullRequest.isDraft ? .draft : .open
        }
    }

    var icon: LucideGlyph {
        switch kind {
        case .open: .gitPullRequestArrow
        case .draft: .gitPullRequestDraft
        case .closed: .gitPullRequestClosed
        case .merged: .gitMerge
        }
    }

    /// Tailwind's emerald-600/300, zinc-500/400, red-600/300 and violet-600/300 at T3's opacities.
    func color(dark: Bool) -> Color {
        switch (kind, dark) {
        case (.open, false): Color(red: 0.0, green: 0.588, blue: 0.412)
        case (.open, true): Color(red: 0.369, green: 0.914, blue: 0.710).opacity(0.9)
        case (.draft, false): Color(red: 0.443, green: 0.443, blue: 0.478)
        case (.draft, true): Color(red: 0.631, green: 0.631, blue: 0.667).opacity(0.8)
        case (.closed, false): Color(red: 0.906, green: 0.0, blue: 0.043)
        case (.closed, true): Color(red: 1.0, green: 0.635, blue: 0.635).opacity(0.9)
        case (.merged, false): Color(red: 0.498, green: 0.133, blue: 0.996)
        case (.merged, true): Color(red: 0.769, green: 0.706, blue: 1.0).opacity(0.9)
        }
    }
}

/// The skill source badge T3 Code puts at a skill row's end: "Personal" in `/`, "Personal Skill" in `$`.
private struct ComposerSkillBadge: View {
    let skill: ComposerSkill
    let suffix: Bool
    let palette: T3Palette

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerSkillBadge.body")
        HStack(spacing: 4) {
            LucideIcon(skill.badgeIcon, size: 12)
            Text(verbatim: skill.badge(withSkillSuffix: suffix))
                .t3Font(size: 11, weight: .medium)
                .lineLimit(1)
        }
        .foregroundStyle(palette.secondaryLabel)
        .padding(.horizontal, 6)
        .frame(height: 18)
        .background(palette.muted, in: RoundedRectangle(cornerRadius: 5))
        .fixedSize()
        .accessibilityHidden(true)
    }
}

/// A row's description, which reports itself for the tooltip while its row is active and the text is cut off.
private struct ComposerCommandDescription: View {
    let text: String
    let active: Bool
    let color: Color
    @State private var width: CGFloat = 0
    @Environment(\.t3Typography) private var typography

    private var truncated: Bool {
        guard !text.isEmpty, width > 0 else { return false }
        let ideal = (text as NSString).size(withAttributes: [.font: typography.interfaceNSFont(size: 12)]).width
        return ideal > width + 0.5
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerCommandDescription.body")
        Text(verbatim: text)
            .t3Font(size: 12)
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { width = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, value in width = value }
                }
            }
            .anchorPreference(key: ComposerMenuTooltipKey.self, value: .bounds) { anchor in
                active && truncated ? ComposerMenuTooltipKey.Tooltip(text: text, anchor: anchor) : nil
            }
    }
}

private struct ComposerMenuTooltipKey: PreferenceKey {
    struct Tooltip {
        let text: String
        let anchor: Anchor<CGRect>
    }

    static var defaultValue: Tooltip? { nil }
    static func reduce(value: inout Tooltip?, nextValue: () -> Tooltip?) {
        DiagnosticActivity.shared.count("ComposerMenuTooltipKey.reduce")
        if value == nil { value = nextValue() }
    }
}

private struct ComposerMenuTooltip: View {
    private static let padding: CGFloat = 8
    let text: String
    let width: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    /// The bubble's width: the text on one line, or wrapped at 360pt or the room there is.
    static func width(of text: String, limit: CGFloat, typography: T3Typography) -> CGFloat {
        let ideal = ceil((text as NSString).size(withAttributes: [.font: typography.interfaceNSFont(size: 12)]).width) + 1
        return min(ideal, max(80, min(limit, 360) - padding * 2)) + padding * 2
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerMenuTooltip.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Text(verbatim: text)
            .t3Font(size: 12)
            .foregroundStyle(palette.foreground)
            .multilineTextAlignment(.leading)
            .frame(width: width - Self.padding * 2, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, Self.padding)
            .padding(.vertical, 4)
            .background(palette.popover, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border) }
            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
            .accessibilityHidden(true)
    }
}

/// A row's label, its description and an optional badge, 8pt apart: the label takes what it needs up to 45% of
/// the row, the badge its own width and the description the rest, each text cut short with an ellipsis
/// (`max-w-[45%] shrink-0` beside `flex-1` and `ms-auto`).
private struct ComposerCommandRowLayout: Layout {
    private static let spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        DiagnosticActivity.shared.count("ComposerCommandRowLayout.sizeThatFits")
        let widths = self.widths(for: proposal.width, subviews: subviews)
        let height = subviews.indices.map {
            subviews[$0].sizeThatFits(ProposedViewSize(width: widths[$0], height: nil)).height
        }.max() ?? 0
        return CGSize(width: proposal.width ?? widths.reduce(Self.spacing * CGFloat(max(0, widths.count - 1)), +),
                      height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        DiagnosticActivity.shared.count("ComposerCommandRowLayout.placeSubviews")
        let widths = self.widths(for: bounds.width, subviews: subviews)
        var x = bounds.minX
        for index in subviews.indices {
            subviews[index].place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading,
                                  proposal: ProposedViewSize(width: widths[index], height: nil))
            x += widths[index] + Self.spacing
        }
    }

    private func widths(for width: CGFloat?, subviews: Subviews) -> [CGFloat] {
        let ideal = subviews.map { $0.sizeThatFits(.unspecified).width }
        guard subviews.count >= 2, let width else { return ideal }
        let badge = subviews.count > 2 ? ideal[2] : 0
        let gaps = Self.spacing * CGFloat(subviews.count - 1)
        let label = min(ideal[0], max(0, width * 0.45))
        let description = max(0, width - label - badge - gaps)
        return subviews.count > 2 ? [label, description, badge] : [label, description]
    }
}

/// The surface above the composer card: the `@`, `/`, `$` or `#` menu while one is open, else whatever the stash
/// shows.
struct ComposerTopMenu<Stash: View>: View {
    @ObservedObject var menu: ComposerCommandMenu
    var maxHeight: CGFloat = .infinity
    @ViewBuilder let stash: () -> Stash

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerTopMenu.body")
        if menu.isOpen {
            ComposerCommandMenuView(menu: menu, maxHeight: maxHeight)
        } else {
            stash()
        }
    }
}

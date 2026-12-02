import Foundation

enum PullRequestInvolvement: String, CaseIterable, Codable, Hashable, Sendable {
    case all, reviewing, authored

    var title: String {
        switch self {
        case .all: GitHubStateFilter.all.title
        case .reviewing: String(localized: "Reviewing")
        case .authored: String(localized: "Authored")
        }
    }
}

enum PullRequestListSort: String, CaseIterable, Codable, Hashable, Sendable {
    case ready, blocked, updated, newest, oldest, largest, smallest

    var title: String {
        switch self {
        case .ready: String(localized: "Merge readiness")
        case .blocked: String(localized: "Blocked on me")
        case .updated: String(localized: "Recently updated")
        case .newest: String(localized: "Newest shown")
        case .oldest: String(localized: "Oldest shown")
        case .largest: String(localized: "Largest shown")
        case .smallest: String(localized: "Smallest shown")
        }
    }
}

enum PullRequestDraftFilter: String, CaseIterable, Codable, Hashable, Sendable {
    case only, hide

    var title: String {
        switch self {
        case .only: String(localized: "Drafts only")
        case .hide: String(localized: "Hide drafts")
        }
    }
}

enum PullRequestReviewFilter: String, CaseIterable, Codable, Hashable, Sendable {
    case approved, changesRequested = "changes_requested", required, none

    var title: String {
        switch self {
        case .approved: String(localized: "Approved")
        case .changesRequested: String(localized: "Changes requested")
        case .required: String(localized: "Review required")
        case .none: String(localized: "No reviews")
        }
    }
}

enum PullRequestChecksFilter: String, CaseIterable, Codable, Hashable, Sendable {
    case passing = "success", failing = "failure"

    var title: String {
        switch self {
        case .passing: String(localized: "Passing")
        case .failing: String(localized: "Failing")
        }
    }
}

struct PullRequestListPreferences: Codable, Equatable, Sendable {
    var projectID: UUID?
    var repository: String?
    var involvement: PullRequestInvolvement = .all
    var state: GitHubStateFilter = .open
    var sort: PullRequestListSort = .ready
    var text = ""
    var draft: PullRequestDraftFilter?
    var review: PullRequestReviewFilter?
    var checks: PullRequestChecksFilter?
    var author: String?
    var reviewer: String?
    var labels: [String] = []

    func matches(_ other: Self) -> Bool {
        var lhs = self
        var rhs = other
        lhs.labels = labels.map { $0.lowercased() }.sorted()
        rhs.labels = other.labels.map { $0.lowercased() }.sorted()
        return lhs == rhs
    }
}

struct PullRequestSavedView: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    var preferences: PullRequestListPreferences
}

@MainActor
struct PullRequestViewStore {
    private static let key = "GitHubPullRequestList"
    private let defaults: UserDefaults

    struct State: Codable, Equatable {
        var preferences = PullRequestListPreferences()
        var views: [PullRequestSavedView] = []
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func read() -> State {
        guard let data = defaults.data(forKey: Self.key),
              let state = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return state
    }

    func write(_ state: State) {
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: Self.key)
        }
    }
}

struct PullRequestListQuery: Hashable, Sendable {
    var state: GitHubStateFilter
    var involvement: PullRequestInvolvement
    var text = ""
    var repositories: Set<String> = []
    var draft: PullRequestDraftFilter?
    var review: PullRequestReviewFilter?
    var checks: PullRequestChecksFilter?
    var author: String?
    var reviewer: String?
    var labelGroups: [[String]]
    var excludedLabels: [String] = []

    init(_ preferences: PullRequestListPreferences) throws {
        state = preferences.state
        involvement = preferences.involvement
        draft = preferences.draft
        review = preferences.review
        checks = preferences.checks
        author = preferences.author
        reviewer = preferences.reviewer
        labelGroups = preferences.labels.map { [$0] }

        let input = String(preferences.text.prefix(200))
        guard input.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) || $0 == "\t" || $0 == "\n" }) else {
            throw GitHubReader.ReadError.invalidSearch
        }
        let tokens = input.matches(of: #/(?:[^\s"]|"[^"]*")+/#).map { String($0.0) }
        guard input.filter({ $0 == "\"" }).count.isMultiple(of: 2) else {
            throw GitHubReader.ReadError.invalidSearch
        }

        var words: [String] = []
        var typedLabels: [[String]] = []
        var typedAuthors: [String] = []
        for token in tokens {
            guard let qualifier = token.wholeMatch(of: #/(-?)([A-Za-z][A-Za-z0-9_-]*):(.+)/#) else {
                words.append(Self.unquote(token))
                continue
            }
            let key = qualifier.2.lowercased()
            let value = Self.unquote(qualifier.3)
            let negated = !qualifier.1.isEmpty
            switch (key, value.lowercased(), negated) {
            case ("is", "draft", _): draft = negated ? .hide : .only
            case ("is", _, false), ("state", _, false):
                state = GitHubStateFilter(rawValue: value.lowercased()) ?? state
            case ("repo", _, false):
                let parts = value.split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 2, let repository = GitHubRepository(owner: parts[0], name: parts[1]) else {
                    throw GitHubReader.ReadError.invalidSearch
                }
                repositories.insert(repository.slug)
            case ("author", _, false): typedAuthors.append(value)
            case ("reviewer", _, false), ("review-requested", _, false), ("team-review-requested", _, false):
                reviewer = value
            case ("draft", "true", _): draft = negated ? .hide : .only
            case ("draft", "false", _): draft = negated ? .only : .hide
            case ("review", _, false):
                let aliases: [String: PullRequestReviewFilter] = ["review-required": .required, "changes-requested": .changesRequested]
                review = PullRequestReviewFilter(rawValue: value.lowercased()) ?? aliases[value.lowercased()] ?? review
            case ("checks", _, false), ("status", _, false):
                let aliases: [String: PullRequestChecksFilter] = ["passing": .passing, "failing": .failing]
                checks = PullRequestChecksFilter(rawValue: value.lowercased()) ?? aliases[value.lowercased()] ?? checks
            case ("sort", _, _), ("is", _, _), ("state", _, _), ("repo", _, _), ("org", _, _), ("user", _, _),
                 ("archived", _, _):
                break
            default:
                guard key == "label" || !value.hasPrefix("/") else {
                    words.append(Self.unquote(token))
                    continue
                }
                let labels = qualifier.3.matches(of: #/(?:[^,"]|"[^"]*")+/#)
                    .map { Self.unquote($0.0) }
                    .filter { !$0.isEmpty }
                    .prefix(10)
                    .map { key == "label" || $0.contains(":") ? $0 : "\(qualifier.2):\($0)" }
                if negated { excludedLabels.append(contentsOf: labels) }
                else if !labels.isEmpty { typedLabels.append(labels) }
            }
        }
        if let first = typedAuthors.first {
            author = Set(typedAuthors.map { $0.trimmingPrefix("@").lowercased() }).count == 1 ? first : nil
        }
        if !typedLabels.isEmpty { labelGroups = Array(typedLabels.prefix(10)) }
        excludedLabels = Array(excludedLabels.prefix(10))
        text = words.filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func removing(_ keys: Set<String>, from input: String) -> String {
        input.matches(of: #/(?:[^\s"]|"[^"]*")+/#).map { String($0.0) }.filter { token in
            guard let qualifier = token.wholeMatch(of: #/(-?)([A-Za-z][A-Za-z0-9_-]*):(.+)/#) else { return true }
            let key = qualifier.2.lowercased()
            if key == "is" {
                let value = unquote(qualifier.3).lowercased()
                if value == "draft" { return !keys.contains("draft") }
                if GitHubStateFilter(rawValue: value) != nil { return !keys.contains("state") }
            }
            if keys.contains("label") {
                var preferences = PullRequestListPreferences()
                preferences.text = token
                if let parsed = try? PullRequestListQuery(preferences),
                   !parsed.labelGroups.isEmpty || !parsed.excludedLabels.isEmpty { return false }
            }
            return !keys.contains(key)
        }.joined(separator: " ")
    }

    var needsViewer: Bool {
        involvement != .all || [author, reviewer].contains { $0?.trimmingPrefix("@").lowercased() == "me" }
    }

    var searchesHost: Bool {
        !text.isEmpty || involvement != .all || draft != nil || review != nil || checks != nil || author != nil
            || reviewer != nil || !labelGroups.isEmpty || !excludedLabels.isEmpty
    }

    var exactNumber: Int? {
        guard let number = Int32(text.trimmingPrefix("#")), number > 0 else { return nil }
        return Int(number)
    }

    func search(in repository: GitHubRepository, viewer: String) -> String {
        var terms = ["repo:\(repository.slug)", "is:pr"]
        switch state {
        case .all: break
        case .closed: terms += ["is:closed", "is:unmerged"]
        default: terms.append("is:\(state.rawValue)")
        }
        if involvement == .authored { terms.append("author:\(Self.quoted(viewer))") }
        if involvement == .reviewing { terms.append("review-requested:\(Self.quoted(viewer))") }
        if let draft { terms.append("draft:\(draft == .only)") }
        if let review { terms.append("review:\(review.rawValue)") }
        if let checks { terms.append("status:\(checks.rawValue)") }
        if let author { terms.append("author:\(Self.quoted(resolve(author, viewer: viewer)))") }
        if let reviewer {
            let qualifier = reviewer.contains("/") ? "team-review-requested" : "review-requested"
            terms.append("\(qualifier):\(Self.quoted(resolve(reviewer, viewer: viewer)))")
        }
        terms += labelGroups.map { "label:\($0.map(Self.quoted).joined(separator: ","))" }
        terms += excludedLabels.map { "-label:\(Self.quoted($0))" }
        if !text.isEmpty { terms.append(exactNumber.map(String.init) ?? Self.quoted(text)) }
        terms.append("sort:updated-desc")
        return terms.joined(separator: " ")
    }

    func resolve(_ name: String, viewer: String) -> String {
        let login = String(name.trimmingPrefix("@"))
        return login.lowercased() == "me" ? viewer : login
    }

    private static func unquote(_ value: some StringProtocol) -> String {
        value.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func quoted(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }
}

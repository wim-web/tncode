import Foundation

struct GitHubPullRequestActivity: Sendable {
    struct Actor: Decodable, Sendable {
        let login: String
        let kind: String

        var isBot: Bool { kind == "Bot" || login.hasSuffix("[bot]") }

        private enum CodingKeys: String, CodingKey {
            case login
            case kind = "__typename"
        }
    }

    enum Reaction: String, Codable, CaseIterable, Identifiable, Sendable {
        case thumbsUp = "THUMBS_UP", thumbsDown = "THUMBS_DOWN", laugh = "LAUGH"
        case hooray = "HOORAY", confused = "CONFUSED", heart = "HEART", rocket = "ROCKET", eyes = "EYES"

        var id: Self { self }

        var glyph: String {
            switch self {
            case .thumbsUp: "👍"
            case .thumbsDown: "👎"
            case .laugh: "😄"
            case .hooray: "🎉"
            case .confused: "😕"
            case .heart: "❤️"
            case .rocket: "🚀"
            case .eyes: "👀"
            }
        }

        var label: String {
            switch self {
            case .thumbsUp: String(localized: "Thumbs up")
            case .thumbsDown: String(localized: "Thumbs down")
            case .laugh: String(localized: "Laugh")
            case .hooray: String(localized: "Hooray")
            case .confused: String(localized: "Confused")
            case .heart: String(localized: "Heart")
            case .rocket: String(localized: "Rocket")
            case .eyes: String(localized: "Eyes")
            }
        }
    }

    struct ReactionGroup: Decodable, Sendable {
        struct Reactors: Decodable, Sendable {
            let totalCount: Int
        }

        let content: Reaction
        let viewerHasReacted: Bool
        let reactors: Reactors
    }

    struct Comment: Decodable, Identifiable, Sendable {
        enum Kind: String, Decodable, Sendable {
            case discussion = "IssueComment"
            case inline = "PullRequestReviewComment"
            case review = "PullRequestReview"
        }

        let kind: Kind
        let id: String
        let author: Actor?
        let body: String
        let createdAt: Date
        let submittedAt: Date?
        let lastEditedAt: Date?
        let url: URL
        let state: String?
        let isMinimized: Bool
        let viewerCanUpdate: Bool
        let viewerCanReact: Bool
        let reactionGroups: [ReactionGroup]?
        let pullRequestReview: PullRequestActivityNodeID?

        var date: Date { submittedAt ?? createdAt }
        var isVerdict: Bool { state == "APPROVED" || state == "CHANGES_REQUESTED" }
        var isPublished: Bool { state != "PENDING" }

        private enum CodingKeys: String, CodingKey {
            case kind = "__typename"
            case id, author, body, createdAt, submittedAt, lastEditedAt, url, state, isMinimized
            case viewerCanUpdate, viewerCanReact, reactionGroups, pullRequestReview
        }
    }

    struct Thread: Identifiable, Sendable {
        let id: String
        let path: String
        let line: Int?
        let startLine: Int?
        let isResolved: Bool
        let isOutdated: Bool
        let viewerCanReply: Bool
        let viewerCanResolve: Bool
        let viewerCanUnresolve: Bool
        let comments: [Comment]

        var root: Comment { first }
        private let first: Comment

        fileprivate init?(page: ThreadPage, comments: [Comment]) {
            guard let first = comments.first else { return nil }
            id = page.id
            path = page.path
            line = page.line ?? page.originalLine
            startLine = page.startLine ?? page.originalStartLine
            isResolved = page.isResolved
            isOutdated = page.isOutdated
            viewerCanReply = page.viewerCanReply
            viewerCanResolve = page.viewerCanResolve
            viewerCanUnresolve = page.viewerCanUnresolve
            self.comments = comments
            self.first = first
        }

        var location: String {
            guard let line else { return path }
            if let startLine, startLine < line { return "\(path):\(startLine)–\(line)" }
            return "\(path):\(line)"
        }
    }

    struct Commit: Decodable, Sendable {
        struct Author: Decodable, Sendable {
            let name: String?
            let avatarUrl: String?
            let user: Actor?
        }

        let oid: String
        let messageHeadline: String
        let additions: Int?
        let deletions: Int?
        let committedDate: Date
        let author: Author?
    }

    struct History: Decodable, Sendable {
        struct Named: Decodable, Sendable {
            let name: String
        }

        struct Person: Decodable, Sendable {
            let login: String?
            let slug: String?
        }

        let kind: String
        let actor: Actor?
        let createdAt: Date
        let url: URL?
        let label: Named?
        let assignee: Person?
        let requestedReviewer: Person?
        let mergeRefName: String?
        let previousTitle: String?
        let currentTitle: String?
        let previousRefName: String?
        let currentRefName: String?
        let beforeCommit: PullRequestActivityRevision?
        let afterCommit: PullRequestActivityRevision?
        let dismissalMessage: String?
        let reason: String?

        var title: String {
            switch kind {
            case "ClosedEvent": String(localized: "Closed the pull request")
            case "ReopenedEvent": String(localized: "Reopened the pull request")
            case "MergedEvent": String(localized: "Merged into \(mergeRefName ?? "")")
            case "LabeledEvent": String(localized: "Added label \(label?.name ?? "")")
            case "UnlabeledEvent": String(localized: "Removed label \(label?.name ?? "")")
            case "AssignedEvent": String(localized: "Assigned @\(assignee?.login ?? "")")
            case "UnassignedEvent": String(localized: "Unassigned @\(assignee?.login ?? "")")
            case "RenamedTitleEvent": String(localized: "Changed the title")
            case "BaseRefChangedEvent": String(localized: "Changed the base branch")
            case "HeadRefForcePushedEvent": String(localized: "Force-pushed the head branch")
            case "ReadyForReviewEvent": String(localized: "Marked ready for review")
            case "ConvertToDraftEvent": String(localized: "Converted to draft")
            case "ReviewRequestedEvent": String(localized: "Requested review from @\(reviewer)")
            case "ReviewRequestRemovedEvent": String(localized: "Removed review request for @\(reviewer)")
            case "ReviewDismissedEvent": String(localized: "Dismissed a review")
            case "AddedToMergeQueueEvent": String(localized: "Added to the merge queue")
            case "RemovedFromMergeQueueEvent": String(localized: "Removed from the merge queue")
            case "CrossReferencedEvent": String(localized: "Referenced this pull request")
            default: String(localized: "Updated the pull request")
            }
        }

        var detail: String? {
            switch kind {
            case "RenamedTitleEvent": transition(previousTitle, currentTitle)
            case "BaseRefChangedEvent": transition(previousRefName, currentRefName)
            case "HeadRefForcePushedEvent": transition(beforeCommit.map { String($0.oid.prefix(7)) },
                                                       afterCommit.map { String($0.oid.prefix(7)) })
            case "ReviewDismissedEvent": dismissalMessage
            case "RemovedFromMergeQueueEvent": reason
            default: nil
            }
        }

        private var reviewer: String { requestedReviewer?.login ?? requestedReviewer?.slug ?? "" }

        private func transition(_ before: String?, _ after: String?) -> String? {
            guard let before, let after else { return nil }
            return "\(before) → \(after)"
        }

        private enum CodingKeys: String, CodingKey {
            case kind = "__typename"
            case actor, createdAt, url, label, assignee, requestedReviewer, mergeRefName
            case previousTitle, currentTitle, previousRefName, currentRefName, beforeCommit, afterCommit
            case dismissalMessage, reason
        }
    }

    enum Entry: Identifiable, Sendable {
        case comment(Comment)
        case thread(Thread)
        case commit(String, Commit)
        case history(String, History)

        var id: String {
            switch self {
            case .comment(let comment): comment.id
            case .thread(let thread): thread.id
            case .commit(let id, _), .history(let id, _): id
            }
        }

        var date: Date {
            switch self {
            case .comment(let comment): comment.date
            case .thread(let thread): thread.root.date
            case .commit(_, let commit): commit.committedDate
            case .history(_, let history): history.createdAt
            }
        }

        var url: URL? {
            switch self {
            case .comment(let comment): comment.url
            case .thread(let thread): thread.root.url
            case .history(_, let history): history.url
            case .commit: nil
            }
        }
    }

    struct Filter {
        var findingsOnly = false
        var unresolvedOnly = false
        var showBots = true

        func includes(_ entry: Entry) -> Bool {
            switch entry {
            case .comment(let comment):
                return !findingsOnly && (!unresolvedOnly || comment.state != "DISMISSED")
                    && (showBots || comment.author?.isBot != true || comment.isVerdict)
            case .thread(let thread):
                return (!unresolvedOnly || !thread.isResolved)
                    && (showBots || thread.comments.contains { $0.author?.isBot != true })
            case .commit, .history:
                return false
            }
        }
    }

    let target: GitHubPullRequestActivityTarget
    let entries: [Entry]

    let participants: [String]
    let unresolvedFindings: [String]
    let counts: (comments: Int, commits: Int)

    init(target: GitHubPullRequestActivityTarget, entries: [Entry]) {
        self.target = target
        self.entries = entries
        var logins = Set<String>()
        var findings: [String] = []
        var counts = (comments: 0, commits: 0)
        for entry in entries {
            switch entry {
            case .comment(let comment):
                if comment.kind == .discussion { counts.comments += 1 }
                if let author = comment.author, !author.isBot { logins.insert(author.login) }
            case .thread(let thread):
                if !thread.isResolved && !thread.isOutdated {
                    findings.append("\(thread.path) \(thread.root.url.absoluteString)\n\(thread.root.body)")
                }
                for comment in thread.comments {
                    if let author = comment.author, !author.isBot { logins.insert(author.login) }
                }
            case .commit:
                counts.commits += 1
            case .history:
                break
            }
        }
        participants = logins.sorted()
        self.counts = counts
        unresolvedFindings = findings
    }

    func entry(for url: URL) -> Entry? {
        guard let anchor = GitHubPullRequestReference.normalizedAnchor(in: url),
              GitHubPullRequestReference.webLink(url.absoluteString)?.reference == target.reference else { return nil }
        return entries.first { entry in
            if let url = entry.url, GitHubPullRequestReference.normalizedAnchor(in: url) == anchor { return true }
            guard case .thread(let thread) = entry else { return false }
            return thread.comments.contains { GitHubPullRequestReference.normalizedAnchor(in: $0.url) == anchor }
        }
    }
}

struct GitHubPullRequestActivityTarget: Sendable {
    let reference: GitHubPullRequestReference
    let id: String
    let viewerID: String
    let viewerDidAuthor: Bool
    let canDiscuss: Bool
    let isOpen: Bool
    let headOID: String

    func allows(_ verdict: GitHubPullRequestReviewVerdict) -> Bool {
        canDiscuss && isOpen && (!viewerDidAuthor || verdict == .comment)
    }
}

struct PullRequestActivityNodeID: Decodable, Sendable {
    let id: String
}

struct PullRequestActivityRevision: Decodable, Sendable {
    let oid: String
}

private typealias Activity = GitHubPullRequestActivity

private struct Page<Node: Decodable>: Decodable {
    struct Info: Decodable {
        let hasNextPage: Bool
        let endCursor: String?
    }

    let nodes: [Node?]
    let pageInfo: Info
}

private struct Pages {
    var cursor: String?
    private var seen = Set<String>()

    mutating func advance<Node>(past page: Page<Node>) throws {
        guard page.pageInfo.hasNextPage else {
            cursor = nil
            return
        }
        guard let next = page.pageInfo.endCursor, !next.isEmpty, seen.insert(next).inserted else {
            throw GitHubPullRequestActivityError.invalidResponse
        }
        cursor = next
    }
}

private struct TimelineNode: Decodable {
    let entry: Activity.Entry?

    private enum CodingKeys: String, CodingKey {
        case kind = "__typename"
        case id, commit
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        switch try fields.decode(String.self, forKey: .kind) {
        case "IssueComment", "PullRequestReview":
            let comment = try Activity.Comment(from: decoder)
            entry = comment.isPublished ? .comment(comment) : nil
        case "PullRequestCommit":
            let commit = try fields.decode(Activity.Commit.self, forKey: .commit)
            guard commit.oid.wholeMatch(of: #/[0-9a-fA-F]{40}/#) != nil else {
                throw GitHubPullRequestActivityError.invalidResponse
            }
            entry = .commit(try fields.decode(String.self, forKey: .id), commit)
        default:
            if let id = try fields.decodeIfPresent(String.self, forKey: .id) {
                entry = .history(id, try Activity.History(from: decoder))
            } else {
                entry = nil
            }
        }
    }
}

private struct ThreadPage: Decodable {
    let id: String
    let path: String
    let line: Int?
    let startLine: Int?
    let originalLine: Int?
    let originalStartLine: Int?
    let isResolved: Bool
    let isOutdated: Bool
    let viewerCanReply: Bool
    let viewerCanResolve: Bool
    let viewerCanUnresolve: Bool
    let comments: Page<Activity.Comment>
}

struct PullRequestActivityResponse: Decodable {
    struct Repository: Decodable {
        let viewerPermission: String?
        let isArchived: Bool
        let pullRequest: PullRequest?
    }

    struct PullRequest: Decodable {
        let id: String
        let number: Int
        let url: String
        let headRefOid: String
        let viewerDidAuthor: Bool
        let locked: Bool
        let state: String
        fileprivate let timelineItems: Page<TimelineNode>?
        fileprivate let reviewThreads: Page<ThreadPage>?
    }

    struct Subject: Decodable {
        let id: String
        let kind: String
        let parent: PullRequestActivityNodeID?
        let issueParent: PullRequestActivityNodeID?
        let body: String?
        let viewerCanUpdate: Bool?
        let viewerCanReact: Bool?
        let viewerCanReply: Bool?
        let viewerCanResolve: Bool?
        let viewerCanUnresolve: Bool?
        let isResolved: Bool?
        let reactionGroups: [GitHubPullRequestActivity.ReactionGroup]?
        fileprivate let comments: Page<Activity.Comment>?

        private enum CodingKeys: String, CodingKey {
            case kind = "__typename"
            case id, parent, issueParent, body, viewerCanUpdate, viewerCanReact, viewerCanReply, viewerCanResolve
            case viewerCanUnresolve, isResolved, reactionGroups, comments
        }
    }

    let viewer: PullRequestActivityNodeID
    let repository: Repository?
    let node: Subject?

    func target(for details: GitHubPullRequestDetails) throws -> GitHubPullRequestActivityTarget {
        guard let request = repository?.pullRequest, !request.id.isEmpty, !viewer.id.isEmpty,
              request.number == details.reference.number,
              GitHubPullRequestReference(url: request.url) == details.reference else {
            throw GitHubPullRequestActivityError.selectionChanged
        }
        guard request.headRefOid == details.headOID else { throw GitHubPullRequestActivityError.headChanged }

        let canWrite = ["ADMIN", "MAINTAIN", "WRITE"].contains(repository?.viewerPermission ?? "")
        return GitHubPullRequestActivityTarget(
            reference: details.reference, id: request.id, viewerID: viewer.id, viewerDidAuthor: request.viewerDidAuthor,
            canDiscuss: repository?.isArchived == false && (!request.locked || canWrite), isOpen: request.state == "OPEN", headOID: request.headRefOid
        )
    }
}

enum GitHubPullRequestActivityError: LocalizedError, Equatable {
    case invalidResponse, selectionChanged, headChanged, permissionDenied, invalidComment, invalidRange
    case emptyReview, rejected, acknowledgementLost
    case commentPosted(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: String(localized: "GitHub returned unreadable pull request activity.")
        case .selectionChanged: String(localized: "The pull request, account, or selected comment changed. Refresh and try again.")
        case .headChanged: String(localized: "The pull request head changed. Refresh and review your line comments before submitting.")
        case .permissionDenied: String(localized: "Your GitHub account can’t make this change.")
        case .invalidComment: String(localized: "Enter a comment of 1 to 65,536 characters.")
        case .invalidRange: String(localized: "A review comment has an invalid file or line range.")
        case .emptyReview: String(localized: "Add a review comment or a line comment before submitting.")
        case .rejected: String(localized: "GitHub rejected the pull request change.")
        case .acknowledgementLost: String(localized: "GitHub did not confirm the change. Check the pull request before retrying.")
        case .commentPosted(let reason): String(localized: "Your comment was posted. Check the pull request state before retrying. \(reason)")
        }
    }
}

private actor ActivityPages {
    let target: GitHubPullRequestActivityTarget
    let onPage: (@MainActor @Sendable (Activity) -> Void)?
    private var entries: [String: Activity.Entry] = [:]
    private var sorted: Activity?

    init(target: GitHubPullRequestActivityTarget, onPage: (@MainActor @Sendable (Activity) -> Void)?) {
        self.target = target
        self.onPage = onPage
    }

    func merge(_ page: [Activity.Entry]) async {
        guard !page.isEmpty || sorted == nil else { return }
        for entry in page { entries[entry.id] = entry }
        sorted = nil
        if let onPage { await onPage(snapshot()) }
    }

    func snapshot() -> Activity {
        if let sorted { return sorted }
        let value = Activity(target: target, entries: entries.values.sorted {
            $0.date == $1.date ? $0.id < $1.id : $0.date < $1.date
        })
        sorted = value
        return value
    }
}

extension GitHubReader {
    func pullRequestActivity(for details: GitHubPullRequestDetails,
                             onPage: (@MainActor @Sendable (GitHubPullRequestActivity) -> Void)? = nil)
        async throws -> GitHubPullRequestActivity {
        let response = try await timelinePage(for: details, before: nil)
        let target = try response.target(for: details)
        let result = ActivityPages(target: target, onPage: onPage)
        guard let page = response.repository?.pullRequest?.timelineItems else {
            throw GitHubPullRequestActivityError.invalidResponse
        }
        await result.merge(page.nodes.compactMap { $0?.entry })
        async let timeline: Void = olderTimeline(after: page, details: details, target: target, result: result)
        async let threads: Void = activityThreads(for: details, target: target, result: result)
        _ = try await (timeline, threads)
        return await result.snapshot()
    }

    func pullRequestActivityTarget(for details: GitHubPullRequestDetails) async throws -> GitHubPullRequestActivityTarget {
        try await readActivity("PullRequestActivityTarget", details: details).target(for: details)
    }

    private func timelinePage(for details: GitHubPullRequestDetails, before cursor: String?) async throws -> PullRequestActivityResponse {
        try await readActivity(
            "PullRequestActivityTimeline", details: details, cursorVariable: "before", cursor: cursor,
            fields: """
            timelineItems(last: 25, before: $before) {
              pageInfo { hasNextPage: hasPreviousPage endCursor: startCursor }
              nodes { \(Self.activityTimelineFields) }
            }
            """
        )
    }

    private func olderTimeline(after firstPage: Page<TimelineNode>, details: GitHubPullRequestDetails,
                               target: GitHubPullRequestActivityTarget, result: ActivityPages) async throws {
        var pages = Pages()
        try pages.advance(past: firstPage)
        while let cursor = pages.cursor {
            let response = try await timelinePage(for: details, before: cursor)
            try response.validate(in: details, against: target)
            guard let page = response.repository?.pullRequest?.timelineItems else {
                throw GitHubPullRequestActivityError.invalidResponse
            }
            await result.merge(page.nodes.compactMap { $0?.entry })
            try pages.advance(past: page)
        }
    }

    private func activityThreads(for details: GitHubPullRequestDetails,
                                 target: GitHubPullRequestActivityTarget, result: ActivityPages) async throws {
        var pages = Pages()
        repeat {
            let response = try await readActivity(
                "PullRequestActivityThreads", details: details, cursorVariable: "after", cursor: pages.cursor, fields: """
                reviewThreads(first: 25, after: $after) {
                  \(Self.activityPage)
                  nodes {
                    \(Self.activityThreadFields)
                    path line startLine originalLine originalStartLine isOutdated
                    comments(first: 6) { \(Self.activityPage) nodes { \(Self.activityInlineFields) } }
                  }
                }
                """
            )
            try response.validate(in: details, against: target)
            guard let page = response.repository?.pullRequest?.reviewThreads else {
                throw GitHubPullRequestActivityError.invalidResponse
            }
            let threads = page.nodes.compactMap { $0 }
            await result.merge(threads.compactMap { thread in
                var ids = Set<String>()
                let comments = thread.comments.nodes.compactMap { $0 }.filter { $0.isPublished && ids.insert($0.id).inserted }
                return Activity.Thread(page: thread, comments: comments).map(Activity.Entry.thread)
            })
            for thread in threads where thread.comments.pageInfo.hasNextPage {
                try await activityThreadComments(thread, details: details, target: target, result: result)
            }
            try pages.advance(past: page)
        } while pages.cursor != nil
    }

    private func activityThreadComments(_ thread: ThreadPage, details: GitHubPullRequestDetails,
                                        target: GitHubPullRequestActivityTarget, result: ActivityPages) async throws {
        var pages = Pages()
        var ids = Set<String>()
        var comments = thread.comments.nodes.compactMap { $0 }.filter { $0.isPublished && ids.insert($0.id).inserted }
        try pages.advance(past: thread.comments)
        while let cursor = pages.cursor {
            let response = try await readActivity(
                "PullRequestActivityReplies", details: details, cursorVariable: "after", cursor: cursor, subjectID: thread.id,
                subjectFields: """
                ... on PullRequestReviewThread {
                  parent: pullRequest { id }
                  comments(first: 25, after: $after) { \(Self.activityPage) nodes { \(Self.activityInlineFields) } }
                }
                """
            )
            try response.validate(in: details, against: target)
            guard let node = response.node, node.kind == "PullRequestReviewThread",
                  node.id == thread.id, node.parent?.id == target.id, let next = node.comments else {
                throw GitHubPullRequestActivityError.selectionChanged
            }
            comments.append(contentsOf: next.nodes.compactMap { $0 }.filter { $0.isPublished && ids.insert($0.id).inserted })
            if let updated = Activity.Thread(page: thread, comments: comments) {
                await result.merge([.thread(updated)])
            }
            try pages.advance(past: next)
        }
    }

    func readActivity(_ operation: String, details: GitHubPullRequestDetails, cursorVariable: String? = nil,
                      cursor: String? = nil, fields: String = "", subjectID: String? = nil,
                      subjectFields: String = "") async throws -> PullRequestActivityResponse {
        let parts = details.reference.repository.slug.split(separator: "/")
        var variables: [String: Any] = ["owner": String(parts[0]), "name": String(parts[1]), "number": details.reference.number]
        var declarations = "$owner: String!, $name: String!, $number: Int!"
        var subject = ""
        if let cursorVariable {
            declarations += ", $\(cursorVariable): String"
            variables[cursorVariable] = cursor
        }
        if let subjectID {
            declarations += ", $subjectId: ID!"
            variables["subjectId"] = subjectID
            subject = "node(id: $subjectId) { __typename id \(subjectFields) }"
        }
        return try await activityGraphQL(
            """
            query \(operation)(\(declarations)) {
              viewer { id }
              repository(owner: $owner, name: $name) {
                viewerPermission isArchived
                pullRequest(number: $number) {
                  id number url headRefOid viewerDidAuthor locked state
                  \(fields)
                }
              }
              \(subject)
            }
            """,
            variables: variables
        )
    }

    func activityGraphQL<Value: Decodable>(_ query: String, variables: [String: Any],
                                          beforeWrite: (@MainActor () throws -> Void)? = nil) async throws -> Value {
        let response = try await activityAPI(
            "graphql", data: JSONSerialization.data(withJSONObject: ["query": query, "variables": variables]),
            beforeWrite: beforeWrite
        )
        let envelope: ActivityEnvelope<Value> = try decodeActivity(response)
        guard envelope.errors?.isEmpty != false, let data = envelope.data else {
            throw GitHubPullRequestActivityError.invalidResponse
        }
        return data
    }

    func activityAPI(_ endpoint: String, data: Data,
                     beforeWrite: (@MainActor () throws -> Void)? = nil) async throws -> WorkspaceCommand.Output {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tncode-pr-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("request.json")
        try data.write(to: input)
        return try await capture(
            ["api", endpoint, "--hostname", "github.com", "--method", "POST",
             "--header", "Content-Type: application/json", "--input", input.path],
            for: .pullRequests, outputLimit: 12 * 1024 * 1024, beforeLaunch: beforeWrite
        )
    }

    func decodeActivity<Value: Decodable>(_ output: WorkspaceCommand.Output) throws -> Value {
        guard !output.truncated else { throw ReadError.responseTooLarge }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date(value, strategy: .iso8601.time(includingFractionalSeconds: true)) {
                return date
            }
            return try Date(value, strategy: .iso8601)
        }
        do {
            return try decoder.decode(Value.self, from: output.bytes)
        } catch {
            throw GitHubPullRequestActivityError.invalidResponse
        }
    }

    private static let activityPage = "pageInfo { hasNextPage endCursor }"
    private static let actorFields = "__typename login"
    static let activityReactions = "reactionGroups { content viewerHasReacted reactors(first: 1) { totalCount } }"
    private static let activityCommentFields = """
        id author { \(actorFields) } body createdAt lastEditedAt url isMinimized
        viewerCanUpdate viewerCanReact \(activityReactions)
        """
    private static let activityInlineFields = """
        __typename \(activityCommentFields) state pullRequestReview { id }
        """
    static let activityThreadFields = "id isResolved viewerCanReply viewerCanResolve viewerCanUnresolve"

    private static let activityTimelineFields = """
        __typename
        ... on IssueComment { \(activityCommentFields) }
        ... on PullRequestReview { \(activityCommentFields) state submittedAt }
        ... on PullRequestCommit {
          id commit { oid messageHeadline committedDate additions deletions author { name avatarUrl(size: 56) user { \(actorFields) } } }
        }
        ... on ClosedEvent { id actor { \(actorFields) } createdAt url }
        ... on ReopenedEvent { id actor { \(actorFields) } createdAt }
        ... on MergedEvent { id actor { \(actorFields) } createdAt url mergeRefName }
        ... on LabeledEvent { id actor { \(actorFields) } createdAt label { name } }
        ... on UnlabeledEvent { id actor { \(actorFields) } createdAt label { name } }
        ... on AssignedEvent {
          id actor { \(actorFields) } createdAt assignee { ... on User { login } ... on Mannequin { login } ... on Bot { login } ... on Organization { login } }
        }
        ... on UnassignedEvent {
          id actor { \(actorFields) } createdAt assignee { ... on User { login } ... on Mannequin { login } ... on Bot { login } ... on Organization { login } }
        }
        ... on RenamedTitleEvent { id actor { \(actorFields) } createdAt previousTitle currentTitle }
        ... on BaseRefChangedEvent { id actor { \(actorFields) } createdAt previousRefName currentRefName }
        ... on HeadRefForcePushedEvent { id actor { \(actorFields) } createdAt beforeCommit { oid } afterCommit { oid } }
        ... on ReadyForReviewEvent { id actor { \(actorFields) } createdAt url }
        ... on ConvertToDraftEvent { id actor { \(actorFields) } createdAt url }
        ... on ReviewRequestedEvent {
          id actor { \(actorFields) } createdAt
          requestedReviewer { ... on User { login } ... on Bot { login } ... on Team { slug: combinedSlug } }
        }
        ... on ReviewRequestRemovedEvent {
          id actor { \(actorFields) } createdAt
          requestedReviewer { ... on User { login } ... on Bot { login } ... on Team { slug: combinedSlug } }
        }
        ... on ReviewDismissedEvent { id actor { \(actorFields) } createdAt url dismissalMessage }
        ... on AddedToMergeQueueEvent { id actor { \(actorFields) } createdAt }
        ... on RemovedFromMergeQueueEvent { id actor { \(actorFields) } createdAt reason }
        ... on CrossReferencedEvent { id actor { \(actorFields) } createdAt: referencedAt url }
        """
}

extension PullRequestActivityResponse {
    @discardableResult
    func validate(in details: GitHubPullRequestDetails,
                  against expected: GitHubPullRequestActivityTarget) throws -> GitHubPullRequestActivityTarget {
        let current = try target(for: details)
        guard current.reference == expected.reference, current.id == expected.id, current.viewerID == expected.viewerID,
              current.headOID == expected.headOID else {
            throw GitHubPullRequestActivityError.selectionChanged
        }
        return current
    }
}

private struct ActivityEnvelope<Value: Decodable>: Decodable {
    struct Failure: Decodable { let message: String }
    let data: Value?
    let errors: [Failure]?
}

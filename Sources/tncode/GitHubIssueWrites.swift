import Foundation

enum GitHubIssueChange: Equatable {
    case title(String)
    case description(String)
    case comment(String)
    case state(GitHubIssueState)
    case membership(GitHubIssueCollection, id: String, present: Bool)

    var payload: [String: String] {
        switch self {
        case .title(let text): ["title": text]
        case .description(let text), .comment(let text): ["body": text]
        case .state(let state):
            ["state": state.closed ? "closed" : "open"].merging(
                state.reason.map { ["state_reason": $0.rawValue] } ?? [:]
            ) { _, new in new }
        case .membership: [:]
        }
    }

    var isComment: Bool {
        if case .comment = self { return true }
        return false
    }

    func matches(_ activity: GitHubIssueActivity, statuses: GitHubIssueStatuses) -> Bool {
        switch self {
        case .title(let text): return text.utf8.elementsEqual(activity.title.utf8)
        case .description(let text): return text.utf8.elementsEqual(activity.body.utf8)
        case .state(let state):
            if let id = state.statusID { return statuses.current?.statusID == id }
            return state.closed == activity.isClosed && (state.reason == nil || state.reason == activity.closeReason)
        case .membership(let collection, let id, let present):
            let members = collection.members(of: activity)
            if members.nodes.contains(where: { $0.id == id }) { return present }
            return !present && !members.pageInfo.hasNextPage
        case .comment: return false
        }
    }

    func checkPermission(_ snapshot: GitHubIssueSnapshot, statuses: GitHubIssueStatuses) throws {
        let activity = snapshot.activity
        let allowed: Bool
        switch self {
        case .comment: allowed = true
        case .title, .description: allowed = activity.viewerCanUpdate
        case .membership: allowed = snapshot.canTriage
        case .state(let state):
            if state.statusID == nil, state.closed, activity.isClosed, let reason = state.reason, reason != activity.closeReason {
                throw GitHubIssueWriteError.reopenFirst
            }
            allowed = statuses.allows(state, for: activity)
        }
        guard allowed else { throw GitHubIssueWriteError.editDenied }
    }

    var needsStatuses: Bool {
        if case .state(let state) = self { return state.statusID != nil }
        return false
    }

    func validate() throws {
        switch self {
        case .title(let text):
            guard !text.isEmpty, text.utf16.count <= 1024 else { throw GitHubIssueWriteError.invalidTitle }
        case .description(let text):
            guard text.utf16.count <= 65_536 else { throw GitHubIssueWriteError.invalidDescription }
        case .comment(let text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf16.count <= 65_536 else {
                throw GitHubIssueWriteError.invalidComment
            }
        case .state, .membership: break
        }
    }
}

enum GitHubIssueWriteError: LocalizedError {
    case invalidTitle, invalidDescription, invalidComment, selectionChanged, editDenied, acknowledgementLost
    case editUnconfirmed, commentUnconfirmed, reopenFirst, writeInProgress, creationUnconfirmed

    var errorDescription: String? {
        switch self {
        case .invalidTitle: String(localized: "Enter an issue title of 1 to 1,024 characters.")
        case .invalidDescription: String(localized: "Enter an issue description of at most 65,536 characters.")
        case .invalidComment: String(localized: "Enter a comment of 1 to 65,536 characters.")
        case .selectionChanged: String(localized: "The selected issue, thread, or checkout changed. Reopen the issue and try again.")
        case .editDenied: String(localized: "Your GitHub CLI account can’t edit this issue.")
        case .acknowledgementLost: String(localized: "GitHub did not confirm the change. Check the result.")
        case .reopenFirst: String(localized: "Reopen the issue before changing its close reason.")
        case .writeInProgress: String(localized: "Another change to this issue is in progress. Check its result before trying again.")
        case .creationUnconfirmed: String(localized: "GitHub has not confirmed issue creation. Check the repository before filing it again.")
        case .editUnconfirmed: String(localized: "GitHub does not show the saved edit. Review the issue and try saving again.")
        case .commentUnconfirmed: String(localized: "GitHub has not confirmed this comment. Check again before posting.")
        }
    }
}

struct GitHubIssueActivity: Decodable {
    struct Comment: Decodable, Identifiable {
        let id: String
        let author: GitHubAuthor?
        let body: String
        let url: String
        let createdAt: Date
        let viewerDidAuthor: Bool

        private enum CodingKeys: String, CodingKey {
            case id, author, body, url, createdAt, viewerDidAuthor
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(String.self, forKey: .id)
            author = try fields.decodeIfPresent(GitHubAuthor.self, forKey: .author)
            body = try fields.decode(String.self, forKey: .body)
            url = try fields.decode(String.self, forKey: .url)
            viewerDidAuthor = try fields.decode(Bool.self, forKey: .viewerDidAuthor)
            createdAt = try Date(try fields.decode(String.self, forKey: .createdAt), strategy: .iso8601)
        }
    }

    struct Comments: Decodable {
        let totalCount: Int
        let nodes: [Comment]

        var hasCompleteWindow: Bool { nodes.count == min(totalCount, 25) }
    }

    struct PullRequest: Decodable {
        let url: String
        let title: String
        let state: String
    }

    struct ClosingReferences: Decodable {
        let nodes: [PullRequest?]
        let pageInfo: GitHubIssuePageInfo
    }

    let id: String
    let number: Int
    let url: String
    let title: String
    let body: String
    let state: String
    let stateReason: String?
    let author: GitHubAuthor?
    let createdAt: String
    let updatedAt: String
    let closedAt: String?
    let viewerCanUpdate: Bool
    let viewerCanClose: Bool
    let viewerCanReopen: Bool
    var labels: GitHubIssueMembers
    var assignees: GitHubIssueMembers
    let comments: Comments
    let closedByPullRequestsReferences: ClosingReferences?

    var isClosed: Bool { state == "CLOSED" }
    var closeReason: GitHubIssueCloseReason? { stateReason.flatMap { GitHubIssueCloseReason(rawValue: $0.lowercased()) } }
    var standardState: GitHubIssueState {
        guard isClosed else { return .open }
        return GitHubIssueState.standard.first { $0.reason != nil && $0.reason == closeReason } ?? .closed
    }
}

struct GitHubIssueSnapshot {
    let viewerID: String
    let viewerPermission: String?
    let activity: GitHubIssueActivity

    var canTriage: Bool { ["ADMIN", "MAINTAIN", "WRITE", "TRIAGE"].contains(viewerPermission ?? "") }
}

struct PendingIssueComment: Codable {
    let body: String
    let issueID: String
    let viewerID: String
    let previousIDs: [String]

    func isVisible(in current: GitHubIssueSnapshot) -> Bool {
        guard current.activity.id == issueID, current.viewerID == viewerID else { return false }
        let comments = current.activity.comments
        guard comments.hasCompleteWindow else { return false }
        let newComments: ArraySlice<GitHubIssueActivity.Comment>
        if let lastCommentID = previousIDs.last {
            guard let anchor = comments.nodes.firstIndex(where: { $0.id == lastCommentID }) else { return false }
            let known = Set(previousIDs)
            newComments = comments.nodes.suffix(from: anchor + 1).filter { !known.contains($0.id) }[...]
        } else {
            guard comments.totalCount == comments.nodes.count else { return false }
            newComments = comments.nodes[...]
        }
        return newComments.filter { $0.viewerDidAuthor && $0.body.utf8.elementsEqual(body.utf8) }.count == 1
    }
}

enum GitHubIssueReceipt {
    case edit(GitHubIssueChange, issueID: String)
    case comment(PendingIssueComment)

    func matches(_ change: GitHubIssueChange, issueID: String) -> Bool {
        switch (self, change) {
        case (.comment(let pending), .comment(let body)):
            return pending.issueID == issueID && pending.body.utf8.elementsEqual(body.utf8)
        case (.edit(let previous, let id), _):
            return id == issueID && previous == change
        default:
            return false
        }
    }

    init(change: GitHubIssueChange, before: GitHubIssueSnapshot) throws {
        if case .comment(let body) = change {
            guard before.activity.comments.hasCompleteWindow else { throw GitHubReader.ReadError.invalidResponse(.issues) }
            self = .comment(.init(body: body, issueID: before.activity.id, viewerID: before.viewerID,
                                  previousIDs: before.activity.comments.nodes.map(\.id)))
        } else {
            self = .edit(change, issueID: before.activity.id)
        }
    }
}

extension GitHubReader {
    func issueSnapshot(for reference: GitHubIssueReference) async throws -> GitHubIssueSnapshot {
        guard reference.number <= Int32.max else { throw ReadError.invalidResponse(.issues) }
        let query = """
        query NativeIssueDetail($owner:String!, $name:String!, $number:Int!) {
          viewer { id }
          repository(owner:$owner, name:$name) {
            viewerPermission
            issue(number:$number) {
              id number url title body state stateReason author { login } createdAt updatedAt closedAt
              viewerCanUpdate viewerCanClose viewerCanReopen
              labels(first:100) { pageInfo { hasNextPage endCursor } nodes { id name color } }
              assignees(first:100) { pageInfo { hasNextPage endCursor } nodes { id name:login } }
              closedByPullRequestsReferences(first:25, includeClosedPrs:true) {
                pageInfo { hasNextPage endCursor }
                nodes { url title state }
              }
              comments(last:25) {
                totalCount
                nodes { id author { login } body url createdAt viewerDidAuthor }
              }
            }
          }
        }
        """
        let response: IssueSnapshotResponse = try await read(
            issueQuery(query, reference), for: .issues, outputLimit: 12 * 1024 * 1024
        )
        guard var activity = response.data.repository?.issue,
              !response.data.viewer.id.isEmpty, !activity.id.isEmpty, ["OPEN", "CLOSED"].contains(activity.state),
              activity.number == reference.number, GitHubIssueReference(url: activity.url) == reference,
              activity.comments.nodes.count <= activity.comments.totalCount,
              Set(activity.comments.nodes.map(\.id)).count == activity.comments.nodes.count else {
            throw ReadError.invalidResponse(.issues)
        }
        activity.labels = try await completeIssueMembers(.labels, from: activity.labels, issue: activity.id, reference: reference)
        activity.assignees = try await completeIssueMembers(.assignees, from: activity.assignees, issue: activity.id, reference: reference)
        return .init(viewerID: response.data.viewer.id, viewerPermission: response.data.repository?.viewerPermission, activity: activity)
    }

    enum IssueWriteResult { case confirmed, needsReconciliation }

    func writeIssue(
        _ change: GitHubIssueChange, to reference: GitHubIssueReference, issueID: String, beforeLaunch: @escaping @MainActor () throws -> Void
    ) async throws -> IssueWriteResult {
        let graphql = change.graphQL(issueID: issueID)
        let endpoint = graphql == nil
            ? "repos/\(reference.repository.slug)/issues/\(reference.number)" + (change.isComment ? "/comments" : "")
            : "graphql"
        let method = change.isComment || graphql != nil ? "POST" : "PATCH"
        do {
            let output = try await issueWrite(endpoint, method: method, payload: graphql ?? change.payload, beforeLaunch: beforeLaunch)
            guard !output.truncated else { throw GitHubIssueWriteError.acknowledgementLost }
            if graphql != nil {
                return .needsReconciliation
            } else if case .comment(let text) = change {
                guard let response = try? JSONDecoder().decode(CommentWriteResponse.self, from: output.bytes),
                      response.id > 0, GitHubIssueReference(url: response.url) == reference,
                      URLComponents(string: response.url)?.fragment == "issuecomment-\(response.id)",
                      response.body.utf8.elementsEqual(text.utf8) else {
                    throw GitHubIssueWriteError.acknowledgementLost
                }
            } else {
                guard let response = try? JSONDecoder().decode(IssueWriteResponse.self, from: output.bytes),
                      GitHubIssueReference(url: response.url) == reference, response.number == reference.number,
                      response.matches(change) else {
                    throw GitHubIssueWriteError.acknowledgementLost
                }
            }
            return .confirmed
        } catch is CancellationError {
            throw GitHubIssueWriteError.acknowledgementLost
        } catch let error as ReadError {
            switch error {
            case .authentication, .accessDenied, .notFound, .gone, .issueValidation, .cliUnavailable, .launchFailed:
                throw error
            default:
                throw GitHubIssueWriteError.acknowledgementLost
            }
        }
    }

    private struct IssueSnapshotResponse: Decodable {
        struct Data: Decodable {
            struct Viewer: Decodable { let id: String }
            struct Repository: Decodable { let issue: GitHubIssueActivity?; let viewerPermission: String? }
            let viewer: Viewer
            let repository: Repository?
        }
        let data: Data
    }

    private struct IssueWriteResponse: Decodable {
        let number: Int
        let title: String
        let body: String?
        let url: String
        let state: String?
        let state_reason: String?

        func matches(_ change: GitHubIssueChange) -> Bool {
            switch change {
            case .title(let text): text.utf8.elementsEqual(title.utf8)
            case .description(let text): text.utf8.elementsEqual((body ?? "").utf8)
            case .state(let wanted):
                state == (wanted.closed ? "closed" : "open")
                    && (wanted.reason == nil || wanted.reason?.rawValue == state_reason)
            default: false
            }
        }

        private enum CodingKeys: String, CodingKey {
            case number, title, body, state, state_reason
            case url = "html_url"
        }
    }

    private struct CommentWriteResponse: Decodable {
        let id: Int
        let body: String
        let url: String

        private enum CodingKeys: String, CodingKey {
            case id, body
            case url = "html_url"
        }
    }
}

extension GitHubIssueChange {
    fileprivate func graphQL(issueID: String) -> [String: Any]? {
        let query: String
        let variables: [String: Any]
        switch self {
        case .state(let state):
            guard let statusID = state.statusID else { return nil }
            query = """
            mutation($issue:ID!, $status:ID!) {
              setIssueStatus(input:{issueId:$issue, statusId:$status}) { clientMutationId }
            }
            """
            variables = ["issue": issueID, "status": statusID]
        case .membership(let kind, let id, let present):
            let operation = switch (kind, present) {
            case (.labels, true): "addLabelsToLabelable"
            case (.labels, false): "removeLabelsFromLabelable"
            case (.assignees, true): "addAssigneesToAssignable"
            case (.assignees, false): "removeAssigneesFromAssignable"
            }
            let subject = kind == .labels ? "labelableId" : "assignableId"
            let input = kind == .labels ? "labelIds" : "assigneeIds"
            query = """
            mutation($issue:ID!, $member:ID!) {
              \(operation)(input:{\(subject):$issue, \(input):[$member]}) { clientMutationId }
            }
            """
            variables = ["issue": issueID, "member": id]
        default:
            return nil
        }
        return ["query": query, "variables": variables]
    }
}

extension GitHubReader {
    func issueWrite(_ endpoint: String, method: String, payload: [String: Any],
                    beforeLaunch: @escaping @MainActor () throws -> Void) async throws -> WorkspaceCommand.Output {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("change.json")
        try JSONSerialization.data(withJSONObject: payload).write(to: input)
        return try await capture(
            ["api", endpoint, "--hostname", "github.com", "--method", method,
             "--header", "Content-Type: application/json", "--input", input.path], for: .issues, beforeLaunch: beforeLaunch
        )
    }
}

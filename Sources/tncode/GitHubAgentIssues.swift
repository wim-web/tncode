import Foundation

enum IssueTool: String, CaseIterable {
    case list = "list_issues"
    case read = "read_issue"
    case create = "create_issue"
    case comment = "comment_on_issue"
    case state = "set_issue_state"
    case link = "link_issue"
    case unlink = "unlink_issue"
    case listLinks = "list_thread_issues"

    var needsApproval: Bool {
        switch self {
        case .list, .read, .listLinks: false
        default: true
        }
    }
}

struct IssueToolArguments: Decodable {
    let projectId: UUID?
    let threadId: UUID?
    let url: String?
    let key: String?
    let state: String?
    let scope: String?
    let query: String?
    let limit: Int?
    let cursors: [String: String]?
    let title: String?
    let body: String?
    let labels: [String]?
    let assignees: [String]?

    func reference(in repository: GitHubRepository?) throws -> GitHubIssueReference {
        if let url, let reference = GitHubIssueReference(url: url.trimmingCharacters(in: .whitespacesAndNewlines)),
           reference.number <= Int32.max, key == nil {
            return reference
        }
        if url == nil, let repository, let key = key?.trimmingCharacters(in: .whitespacesAndNewlines),
           let digits = key.wholeMatch(of: #/#?([0-9]+)/#)?.1, let number = Int(digits), number <= Int32.max,
           let reference = GitHubIssueReference(repository: repository, number: number) {
            return reference
        }
        throw WorkspaceError(String(localized: "Pass a GitHub issue URL or a positive issue key such as #42."))
    }
}

struct GitHubAgentIssues {
    let reader: GitHubReader
    let projectID: UUID

    func identity(_ ref: GitHubIssueReference) -> [String: Any] {
        ["projectId": projectID.uuidString.lowercased(), "tracker": "github", "host": "github.com", "scope": ref.repository.slug,
         "key": String(ref.number), "displayKey": "#\(ref.number)", "url": ref.url.absoluteString]
    }

    func list(_ args: IssueToolArguments, in repository: GitHubRepository) async throws -> [String: Any] {
        let limit = args.limit ?? 50
        let text = args.query ?? ""
        let cursor = args.cursors?[repository.slug]
        guard (1...100).contains(limit), text.count <= 200,
              let filter = GitHubStateFilter(rawValue: args.state ?? "open"), GitHubBrowseKind.issues.filters.contains(filter),
              args.cursors?.keys.allSatisfy({ $0 == repository.slug }) != false,
              cursor.map({ !$0.isEmpty && $0.utf8.count <= 4096 && !$0.contains("\0") }) != false else {
            throw WorkspaceError(String(localized: "Invalid issue list filters or cursor."))
        }
        let query = GitHubListQuery(.issues, filter, text: text, agentIssueLimit: limit)
        let page = try await reader.agentIssuePage(query, in: repository, cursor: cursor)
        let issues = page.items.compactMap { item -> [String: Any]? in
            guard let ref = GitHubIssueReference(repository: repository, number: item.number) else { return nil }
            let reason = item.stateReason.flatMap { GitHubIssueCloseReason(rawValue: $0.lowercased()) }
            let state = item.state == "OPEN" ? GitHubIssueState.open
                : reason.map { GitHubIssueState(name: $0.name, closed: true, reason: $0) } ?? .closed
            var result = identity(ref)
            result["title"] = item.title
            result["state"] = state.toolValue
            result["labels"] = item.labelNames
            result["assignees"] = item.assignees?.nodes.map(\.login) ?? []
            result["author"] = item.author?.login as Any? ?? NSNull()
            result["updatedAt"] = item.updatedAt as Any? ?? NSNull()
            result["commentCount"] = item.comments?.totalCount ?? 0
            return result
        }
        return ["issues": issues, "nextCursors": page.next.map { [repository.slug: $0.cursor] } ?? [:], "errors": []]
    }

    func read(_ ref: GitHubIssueReference, writable: Bool) async throws -> [String: Any] {
        let snapshot = try await reader.issueSnapshot(for: ref)
        let issue = snapshot.activity
        let statuses = try await reader.issueStatuses(for: ref, issueID: issue.id)
        var result = identity(ref)
        result["title"] = issue.title
        result["state"] = (statuses.current ?? issue.standardState).toolValue
        result["writable"] = writable
        result["states"] = statuses.states.map(\.toolValue)
        result["capabilities"] = ["create": writable, "edit": writable && issue.viewerCanUpdate, "comment": writable,
                                  "labels": writable && snapshot.canTriage, "assignees": writable && snapshot.canTriage,
                                  "linkedPullRequests": true]
        result["author"] = issue.author?.login as Any? ?? NSNull()
        result["assignees"] = issue.assignees.nodes.map(\.name)
        result["labels"] = issue.labels.nodes.map(\.name)
        result["createdAt"] = issue.createdAt
        result["updatedAt"] = issue.updatedAt
        result["closedAt"] = issue.closedAt as Any? ?? NSNull()
        result["body"] = issue.body
        result["comments"] = issue.comments.nodes.map { comment in
            ["id": comment.id, "author": comment.author?.login as Any? ?? NSNull(), "body": comment.body,
             "createdAt": comment.createdAt.ISO8601Format()]
        }
        result["commentsTruncated"] = issue.comments.nodes.count < issue.comments.totalCount
        result["linkedPullRequests"] = issue.closedByPullRequestsReferences?.nodes.compactMap { item -> [String: Any]? in
            guard let item, GitHubPullRequestReference(url: item.url) != nil else { return nil }
            return ["url": item.url, "title": item.title, "state": item.state.lowercased(), "closesIssue": true]
        } ?? []
        result["linkedPullRequestsTruncated"] = issue.closedByPullRequestsReferences?.pageInfo.hasNextPage == true
        return result
    }
}

struct GitHubIssueCreation: Codable, Equatable {
    let title: String
    let body: String
    let labels: [String]
    let assignees: [String]

    init(_ args: IssueToolArguments) throws {
        title = args.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        body = args.body ?? ""
        labels = try Self.names(args.labels ?? [], limit: 50)
        assignees = try Self.names(args.assignees ?? [], limit: 25)
        try GitHubIssueChange.title(title).validate()
        try GitHubIssueChange.description(body).validate()
    }

    private static func names(_ values: [String], limit: Int) throws -> [String] {
        let trimmed = values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard trimmed.count <= limit, trimmed.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
            throw WorkspaceError(String(localized: "Invalid issue labels or assignees."))
        }
        return GitHubPullRequestFilterOptions.unique(trimmed).sorted()
    }

    var payload: [String: Any] { ["title": title, "body": body, "labels": labels, "assignees": assignees] }

    func matches(title: String, body: String, labels: [String], assignees: [String]) -> Bool {
        self.title.utf8.elementsEqual(title.utf8) && self.body.utf8.elementsEqual(body.utf8)
            && Set(self.labels.map { $0.lowercased() }) == Set(labels.map { $0.lowercased() })
            && Set(self.assignees.map { $0.lowercased() }) == Set(assignees.map { $0.lowercased() })
    }
}

struct PendingIssueCreation: Codable {
    let input: GitHubIssueCreation
    let viewerID: String
    let previousNumber: Int
}

extension GitHubReader {
    func issueCreationBaseline(in repository: GitHubRepository) async throws -> (viewerID: String, number: Int) {
        let window = try await issueCreationWindow(in: repository, limit: 1)
        return (window.viewer.id, window.repository.issues.nodes.compactMap { $0?.number }.max() ?? 0)
    }

    func reconcileIssueCreation(_ pending: PendingIssueCreation, in repository: GitHubRepository) async throws -> GitHubIssueReference {
        let window = try await issueCreationWindow(in: repository, limit: 25)
        let issues = window.repository.issues
        let nodes = issues.nodes.compactMap { $0 }
        guard window.viewer.id == pending.viewerID,
              !issues.pageInfo.hasNextPage || nodes.contains(where: { $0.number <= pending.previousNumber }) else {
            throw GitHubIssueWriteError.creationUnconfirmed
        }
        let matches = nodes.filter {
            $0.number > pending.previousNumber && $0.author?.login.lowercased() == window.viewer.login.lowercased()
                && pending.input.matches(title: $0.title, body: $0.body, labels: $0.labels.nodes.map(\.name),
                                         assignees: $0.assignees.nodes.map(\.name))
        }
        guard matches.count == 1, let issue = matches.first, let ref = GitHubIssueReference(url: issue.url),
              ref.repository == repository, ref.number == issue.number else {
            throw GitHubIssueWriteError.creationUnconfirmed
        }
        return ref
    }

    func createIssue(_ input: GitHubIssueCreation, in repository: GitHubRepository,
                     beforeLaunch: @escaping @MainActor () throws -> Void) async throws -> GitHubIssueReference {
        do {
            let result = try await issueWrite("repos/\(repository.slug)/issues", method: "POST", payload: input.payload,
                                              beforeLaunch: beforeLaunch)
            guard !result.truncated, let created = try? JSONDecoder().decode(CreatedIssue.self, from: result.bytes),
                  let ref = GitHubIssueReference(url: created.html_url), ref.repository == repository,
                  ref.number == created.number, input.title.utf8.elementsEqual(created.title.utf8) else {
                throw GitHubIssueWriteError.acknowledgementLost
            }
            guard input.matches(title: created.title, body: created.body ?? "", labels: created.labels.map(\.name),
                                assignees: created.assignees.map(\.login)) else {
                throw WorkspaceError(String(localized: "GitHub created \(ref.url.absoluteString) but did not apply all requested fields."))
            }
            return ref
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

    private func issueCreationWindow(in repository: GitHubRepository, limit: Int) async throws -> IssueCreationWindow.Data {
        let query = """
        query NativeIssueCreationWindow($owner:String!, $name:String!) {
          viewer { id login }
          repository(owner:$owner, name:$name) {
            nameWithOwner
            issues(first:\(limit), orderBy:{field:CREATED_AT,direction:DESC}) {
              pageInfo { hasNextPage endCursor }
              nodes { url number title body author { login }
                labels(first:50) { nodes { name } }
                assignees(first:25) { nodes { name:login } }
              }
            }
          }
        }
        """
        let result: IssueCreationWindow = try await read(repositoryQuery(query, repository), for: .issues,
                                                        outputLimit: 12 * 1024 * 1024)
        guard result.data.repository.nameWithOwner.lowercased() == repository.slug,
              !result.data.viewer.id.isEmpty, !result.data.viewer.login.isEmpty else {
            throw ReadError.invalidResponse(.issues)
        }
        return result.data
    }

    private struct IssueCreationWindow: Decodable {
        struct Data: Decodable {
            struct Viewer: Decodable { let id: String; let login: String }
            struct Repository: Decodable {
                struct Issues: Decodable {
                    struct Issue: Decodable {
                        struct Values: Decodable { let nodes: [GitHubLabel] }
                        let url: String
                        let number: Int
                        let title: String
                        let body: String
                        let author: GitHubAuthor?
                        let labels: Values
                        let assignees: Values
                    }
                    let nodes: [Issue?]
                    let pageInfo: GitHubIssuePageInfo
                }
                let nameWithOwner: String
                let issues: Issues
            }
            let viewer: Viewer
            let repository: Repository
        }
        let data: Data
    }

    private struct CreatedIssue: Decodable {
        let html_url: String
        let number: Int
        let title: String
        let body: String?
        let labels: [GitHubLabel]
        let assignees: [GitHubAuthor]
    }
}

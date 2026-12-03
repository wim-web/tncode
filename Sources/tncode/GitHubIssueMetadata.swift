import Foundation

enum GitHubIssueCloseReason: String, CaseIterable {
    case completed, notPlanned = "not_planned", duplicate

    var name: String {
        switch self {
        case .completed: "Completed"
        case .notPlanned: "Not planned"
        case .duplicate: "Duplicate"
        }
    }
}

struct GitHubIssueState: Equatable {
    let name: String
    let closed: Bool
    var reason: GitHubIssueCloseReason?
    var statusID: String?

    static let open = Self(name: "Open", closed: false)
    static let closed = Self(name: "Closed", closed: true)
    static let standard = [open] + GitHubIssueCloseReason.allCases.map { Self(name: $0.name, closed: true, reason: $0) }

    var label: String {
        if statusID != nil { return name }
        switch reason {
        case .completed: return String(localized: "Completed")
        case .notPlanned: return String(localized: "Not planned")
        case .duplicate: return String(localized: "Duplicate")
        case nil: return closed ? GitHubStateFilter.closed.title : GitHubStateFilter.open.title
        }
    }

    var toolValue: [String: Any] {
        var result: [String: Any] = ["name": name, "category": closed ? "closed" : "open"]
        if let reason { result["closeReason"] = reason.rawValue.replacingOccurrences(of: "_", with: "-") }
        return result
    }
}

enum GitHubIssueCollection: String, Identifiable {
    case labels, assignees

    var id: Self { self }

    func members(of activity: GitHubIssueActivity) -> GitHubIssueMembers {
        switch self {
        case .labels: activity.labels
        case .assignees: activity.assignees
        }
    }
}

struct GitHubIssueMember: Decodable, Identifiable {
    let id: String
    let name: String
    let color: String?
}

struct GitHubIssueMembers: Decodable {
    let nodes: [GitHubIssueMember]
    let pageInfo: GitHubIssuePageInfo
}

struct GitHubIssuePageInfo: Decodable {
    let hasNextPage: Bool
    let endCursor: String?
}

struct GitHubIssueStatuses {
    let current: GitHubIssueState?
    let options: [GitHubIssueState]
    let canSet: Bool

    var states: [GitHubIssueState] { options.isEmpty ? GitHubIssueState.standard : options }

    func allows(_ state: GitHubIssueState, for activity: GitHubIssueActivity) -> Bool {
        if let id = state.statusID {
            return canSet && options.contains { $0.statusID == id }
        }
        if state.closed == activity.isClosed {
            return state.reason == nil || state.reason == activity.closeReason
        }
        return state.closed ? activity.viewerCanClose : activity.viewerCanReopen
    }

    static let unavailable = Self(current: nil, options: [], canSet: false)
}

extension GitHubReader {
    func issueStatuses(for reference: GitHubIssueReference, issueID: String) async throws -> GitHubIssueStatuses {
        let fields = "id name category { key state stateReason }"
        let query = """
        query NativeIssueStatuses($owner:String!, $name:String!, $number:Int!) {
          repository(owner:$owner, name:$name) {
            planningStatuses(first:50) { nodes { \(fields) } }
            issue(number:$number) { id viewerCanSetStatus status { \(fields) } }
          }
        }
        """
        let response: IssueStatusResponse
        do {
            response = try await read(issueQuery(query, reference), for: .issues, reportCommandFailure: true)
        } catch ReadError.readFailed(.issues) {
            return .unavailable
        } catch ReadError.commandRejected(let message) where
            message.localizedCaseInsensitiveContains("planningStatus") ||
            message.localizedCaseInsensitiveContains("viewerCanSetStatus") ||
            message.localizedCaseInsensitiveContains("'status'") ||
            message.localizedCaseInsensitiveContains("Cannot query field \"status\"") {
            return .unavailable
        }
        guard let repository = response.data.repository, repository.issue?.id == issueID else {
            throw ReadError.invalidResponse(.issues)
        }
        return .init(current: repository.issue?.status?.state, options: repository.planningStatuses?.nodes?
            .compactMap { $0?.state } ?? [], canSet: repository.issue?.viewerCanSetStatus == true)
    }

    func issueMembers(_ collection: GitHubIssueCollection, matching text: String, in repository: GitHubRepository,
                      after cursor: String? = nil) async throws -> GitHubIssueMembers {
        _ = try await self.repository(matching: repository)
        let options = switch collection {
        case .labels: "labels(first:50, after:$after, query:$text) { pageInfo { hasNextPage endCursor } nodes { id name color } }"
        case .assignees: "assignableUsers(first:50, after:$after, query:$text) { pageInfo { hasNextPage endCursor } nodes { id name:login } }"
        }
        let query = """
        query NativeIssueMembers($owner:String!, $name:String!, $text:String, $after:String) {
          repository(owner:$owner, name:$name) { nameWithOwner options: \(options) }
        }
        """
        let response: IssueMembersResponse = try await read(
            repositoryQuery(query, repository) + (text.isEmpty ? [] : ["--raw-field", "text=\(text)"])
                + (cursor.map { ["--raw-field", "after=\($0)"] } ?? []), for: .issues
        )
        guard let result = response.data.repository, result.nameWithOwner.lowercased() == repository.slug,
              !result.options.pageInfo.hasNextPage || result.options.pageInfo.endCursor.map({ !$0.isEmpty && $0 != cursor }) == true else {
            throw ReadError.invalidResponse(.issues)
        }
        _ = try await self.repository(matching: repository)
        return result.options
    }

    func completeIssueMembers(_ collection: GitHubIssueCollection, from first: GitHubIssueMembers,
                              issue: String, reference: GitHubIssueReference) async throws -> GitHubIssueMembers {
        guard first.pageInfo.hasNextPage else { return first }
        let fields = collection == .labels ? "id name color" : "id name:login"
        let query = """
        query NativeIssueMemberPage($owner:String!, $name:String!, $number:Int!, $after:String!) {
          repository(owner:$owner, name:$name) {
            issue(number:$number) {
              id
              members: \(collection.rawValue)(first:100, after:$after) { pageInfo { hasNextPage endCursor } nodes { \(fields) } }
            }
          }
        }
        """
        var members = first.nodes
        var page = first.pageInfo
        var cursors = Set<String>()
        while page.hasNextPage {
            guard let cursor = page.endCursor, !cursor.isEmpty, cursors.insert(cursor).inserted else {
                throw ReadError.invalidResponse(.issues)
            }
            let response: IssueMemberPageResponse = try await read(
                issueQuery(query, reference) + ["--raw-field", "after=\(cursor)"], for: .issues
            )
            guard let next = response.data.repository?.issue, next.id == issue else {
                throw ReadError.invalidResponse(.issues)
            }
            members += next.members.nodes
            page = next.members.pageInfo
        }
        var seen = Set<String>()
        return .init(nodes: members.filter { seen.insert($0.id).inserted }, pageInfo: page)
    }

    func repositoryQuery(_ document: String, _ repository: GitHubRepository) -> [String] {
        let parts = repository.slug.split(separator: "/")
        return ["api", "graphql", "--hostname", "github.com", "--raw-field", "query=\(document)",
                "--raw-field", "owner=\(parts[0])", "--raw-field", "name=\(parts[1])"]
    }

    func issueQuery(_ document: String, _ reference: GitHubIssueReference) -> [String] {
        repositoryQuery(document, reference.repository) + ["--field", "number=\(reference.number)"]
    }

    private struct IssueStatusResponse: Decodable {
        struct Data: Decodable {
            struct Repository: Decodable {
                struct Status: Decodable {
                    struct Category: Decodable {
                        let key: String
                        let state: String
                        let stateReason: String?
                    }
                    let id: String
                    let name: String
                    let category: Category

                    var state: GitHubIssueState {
                        let reason = category.stateReason.flatMap { GitHubIssueCloseReason(rawValue: $0.lowercased()) }
                        return .init(name: name, closed: category.state == "CLOSED", reason: reason,
                                     statusID: category.key == "duplicate" ? nil : id)
                    }
                }
                struct Issue: Decodable {
                    let id: String
                    let viewerCanSetStatus: Bool?
                    let status: Status?
                }
                struct Statuses: Decodable { let nodes: [Status?]? }
                let issue: Issue?
                let planningStatuses: Statuses?
            }
            let repository: Repository?
        }
        let data: Data
    }

    private struct IssueMemberPageResponse: Decodable {
        struct Data: Decodable {
            struct Repository: Decodable {
                struct Issue: Decodable {
                    let id: String
                    let members: GitHubIssueMembers
                }
                let issue: Issue?
            }
            let repository: Repository?
        }
        let data: Data
    }

    private struct IssueMembersResponse: Decodable {
        struct Data: Decodable {
            struct Repository: Decodable {
                let nameWithOwner: String
                let options: GitHubIssueMembers
            }
            let repository: Repository?
        }
        let data: Data
    }
}

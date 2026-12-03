import Foundation

struct GitHubPullRequestStack: Sendable {
    struct Layer: Identifiable, Decodable, Equatable, Sendable {
        enum State: String, Sendable { case open = "OPEN", closed = "CLOSED", merged = "MERGED", unknown = "UNKNOWN" }

        let number: Int
        let title: String?
        let isDraft: Bool?
        let headBranch: String
        let headOID: String?
        let state: State

        var id: Int { number }
        var stateLabel: String {
            if state == .unknown { return String(localized: "Unknown") }
            return GitHubItemState.label(state.rawValue, isDraft: isDraft == true)
        }

        fileprivate var revision: Revision {
            Revision(number: number, branch: headBranch, head: headOID, state: state)
        }

        fileprivate struct Revision: Equatable {
            let number: Int
            let branch: String
            let head: String?
            let state: State
        }

        private enum CodingKeys: String, CodingKey {
            case number, title, head, state
            case isDraft = "draft"
            case mergedAt = "merged_at"
        }

        private struct Head: Decodable {
            let ref: String
            let sha: String?
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let head = try values.decode(Head.self, forKey: .head)
            number = try values.decode(Int.self, forKey: .number)
            title = try values.decodeIfPresent(String.self, forKey: .title)
            isDraft = try values.decodeIfPresent(Bool.self, forKey: .isDraft)
            headBranch = head.ref
            headOID = head.sha.flatMap { Self.isOID($0) ? $0.lowercased() : nil }
            let mergedAt = try values.decodeIfPresent(String.self, forKey: .mergedAt)
            let value = try values.decodeIfPresent(String.self, forKey: .state)
            state = mergedAt?.isEmpty == false ? .merged : State(rawValue: value?.uppercased() ?? "") ?? .unknown
        }

        static func isOID(_ value: String) -> Bool {
            value.wholeMatch(of: #/[a-fA-F0-9]{40}/#) != nil
        }
    }

    let reference: GitHubPullRequestReference
    fileprivate let identity: String?
    let number: Int
    let base: String
    let layers: [Layer]
    let selectedIndex: Int

    var selected: Layer { layers[selectedIndex] }
    var mergeLayers: [Layer] { layers[...selectedIndex].filter { $0.state != .merged } }
    var rebaseLayers: [Layer] { layers.filter { $0.state != .merged } }
    var canMergeLayers: Bool {
        selected.state == .open && mergeLayers.allSatisfy { $0.state == .open && $0.isDraft == false && $0.headOID != nil }
    }
    var canRebaseLayers: Bool {
        guard let firstOpen = layers.firstIndex(where: { $0.state != .merged }),
              layers[firstOpen...].allSatisfy({ $0.state == .open && $0.headOID != nil }) else { return false }
        return firstOpen == 0 || layers[firstOpen - 1].headOID != nil
    }

    fileprivate func matches(_ other: Self) -> Bool {
        reference == other.reference && identity == other.identity && number == other.number && base == other.base
            && layers.map(\.revision) == other.layers.map(\.revision)
    }
}

enum GitHubStackMergeMethod: String, CaseIterable, Identifiable, Sendable {
    case merge, squash, rebase

    var id: Self { self }

    var label: LocalizedStringResource {
        switch self {
        case .merge: "Create a merge commit"
        case .squash: "Squash and merge"
        case .rebase: "Rebase and merge"
        }
    }
}

enum GitHubStackAction: Equatable, Sendable {
    case merge(GitHubStackMergeMethod)
    case enableAutoMerge(GitHubStackMergeMethod)
    case cancelAutoMerge
    case rebase
}

enum GitHubStackActionResult: Sendable {
    case merged, enqueued, autoMergeEnabled, autoMergeCancelled, rebased
}

struct GitHubStackAccess: Sendable {
    fileprivate let nodeID: String
    fileprivate let canWrite: Bool
    fileprivate let autoMergeAllowed: Bool
    fileprivate let immediatelyMergeable: Bool
    let mergeMethods: [GitHubStackMergeMethod]
    let autoMergeArmed: Bool
    let isQueued: Bool

    var canMerge: Bool { canWrite && !isQueued && !mergeMethods.isEmpty }
    var canEnableAutoMerge: Bool { canMerge && autoMergeAllowed && !immediatelyMergeable && !autoMergeArmed }
    var canCancelAutoMerge: Bool { canWrite && autoMergeArmed }
    var canRebase: Bool { canWrite }
}

enum GitHubStackError: LocalizedError, Equatable {
    case invalidResponse
    case changed
    case unavailable
    case busy
    case mergeRejected
    case mergePending
    case mergeUnconfirmed
    case branchAccess
    case rebaseStopped(number: Int, updated: Int)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: String(localized: "GitHub returned unreadable stack data.")
        case .changed: String(localized: "The stack changed. Refresh the pull request and review the stack before trying again.")
        case .unavailable: String(localized: "GitHub does not allow this stack action in its current state.")
        case .busy: String(localized: "A stack action is already running.")
        case .mergeRejected: String(localized: "GitHub rejected the stack merge. Check the branch rules and merge requirements.")
        case .mergePending: String(localized: "The stack merge is still running on GitHub. Check its status before trying again.")
        case .mergeUnconfirmed: String(localized: "GitHub did not confirm the stack merge. Check its status before trying again.")
        case .branchAccess: String(localized: "Your GitHub CLI account cannot update every branch in this stack.")
        case .rebaseStopped(let number, let updated):
            String(localized: "Stack rebase stopped at PR #\(number). It updated \(updated) branches before stopping. Check the remote branches before trying again.")
        }
    }
}

private struct StackResponse: Decodable {
    let identity: String?
    let number: Int
    let base: String
    let layers: [GitHubPullRequestStack.Layer]

    private enum CodingKeys: String, CodingKey {
        case id, nodeID = "node_id", number, base, layers = "pull_requests"
    }
    private struct Base: Decodable { let ref: String }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        number = try values.decode(Int.self, forKey: .number)
        if let id = try? values.decode(Int.self, forKey: .id) {
            identity = String(id)
        } else {
            identity = try values.decodeIfPresent(String.self, forKey: .id)
                ?? values.decodeIfPresent(String.self, forKey: .nodeID)
        }
        if let ref = try? values.decode(String.self, forKey: .base) {
            base = ref
        } else {
            base = try values.decode(Base.self, forKey: .base).ref
        }
        layers = try values.decode([GitHubPullRequestStack.Layer].self, forKey: .layers)
    }

    func stack(for reference: GitHubPullRequestReference) throws -> GitHubPullRequestStack {
        guard number > 0, identity?.isEmpty != true, !base.isEmpty,
              layers.allSatisfy({ $0.number > 0 && !$0.headBranch.isEmpty }),
              Set(layers.map(\.number)).count == layers.count,
              let selectedIndex = layers.firstIndex(where: { $0.number == reference.number }) else {
            throw GitHubStackError.invalidResponse
        }
        return GitHubPullRequestStack(reference: reference, identity: identity, number: number,
                                      base: base, layers: layers, selectedIndex: selectedIndex)
    }
}

private struct StackGraphQL<Data: Decodable>: Decodable {
    struct GraphQLError: Decodable { let message: String }
    let data: Data?
    let errors: [GraphQLError]?

    func value() throws -> Data {
        guard let data, errors?.isEmpty != false else { throw GitHubStackError.invalidResponse }
        return data
    }
}

private struct StackAccessResponse: Decodable {
    struct Repository: Decodable {
        struct PullRequest: Decodable {
            struct AutoMergeRequest: Decodable { let mergeMethod: String }
            struct MergeQueueEntry: Decodable { let id: String }
            let id: String
            let number: Int
            let headRefOid: String
            let state: String
            let isDraft: Bool
            let mergeStateStatus: String
            let autoMergeRequest: AutoMergeRequest?
            let mergeQueueEntry: MergeQueueEntry?
        }

        let nameWithOwner: String
        let viewerPermission: String?
        let mergeCommitAllowed: Bool
        let squashMergeAllowed: Bool
        let rebaseMergeAllowed: Bool
        let autoMergeAllowed: Bool
        let pullRequest: PullRequest?
    }

    let repository: Repository?
}

private struct StackAutoMergeResponse: Decodable {
    struct Mutation: Decodable {
        struct PullRequest: Decodable {
            let id: String
            let number: Int
        }
        let pullRequest: PullRequest?
    }
    let enablePullRequestAutoMerge: Mutation?
    let disablePullRequestAutoMerge: Mutation?
}

private struct StackMergeResponse: Decodable {
    enum Status: String, Decodable { case pending, merged, enqueued, failed }
    struct Details: Decodable { let uuid: String? }
    let status: Status
    let details: Details
}

private actor RunningGitHubStackActions {
    static let shared = RunningGitHubStackActions()
    struct Key: Hashable {
        let repository: GitHubRepository
        let number: Int
    }
    struct MergeTicket {
        let endpoint: String
        let uuid: String
    }

    private var running: Set<Key> = []
    private var tickets: [Key: MergeTicket] = [:]

    func perform(
        for key: Key, action: () async throws -> GitHubStackActionResult
    ) async throws -> GitHubStackActionResult {
        guard running.insert(key).inserted else { throw GitHubStackError.busy }
        defer { running.remove(key) }
        return try await action()
    }

    func ticket(for key: Key) -> MergeTicket? { tickets[key] }

    func setTicket(_ ticket: MergeTicket?, for key: Key) {
        tickets[key] = ticket
    }
}

extension GitHubReader {
    func pullRequestStack(for reference: GitHubPullRequestReference) async throws -> GitHubPullRequestStack? {
        let endpoint = "repos/\(reference.repository.slug)/stacks"
        let response: [StackResponse]
        do {
            response = try await read(stackREST("GET", "\(endpoint)?pull_request=\(reference.number)"), for: .pullRequests)
        } catch ReadError.notFound {
            return nil
        }
        guard !response.isEmpty else { return nil }
        guard response.count == 1 else { throw GitHubStackError.invalidResponse }
        let listed = try response[0].stack(for: reference)
        let details: StackResponse = try await read(stackREST("GET", "\(endpoint)/\(listed.number)"), for: .pullRequests)
        let stack = try details.stack(for: reference)
        guard listed.number == stack.number, listed.base == stack.base,
              listed.identity == nil || stack.identity == nil || listed.identity == stack.identity,
              listed.layers.count == stack.layers.count,
              zip(listed.layers, stack.layers).allSatisfy({ prior, current in
                  prior.number == current.number && prior.headBranch == current.headBranch
                      && (prior.state == .unknown || prior.state == current.state)
                      && (prior.headOID == nil || prior.headOID == current.headOID)
              }) else {
            throw GitHubStackError.changed
        }
        return stack
    }

    func pullRequestStackAccess(for stack: GitHubPullRequestStack, shownHead: String) async throws -> GitHubStackAccess {
        let query = """
        query StackAccess($owner: String!, $name: String!, $number: Int!) {
          repository(owner: $owner, name: $name) {
            nameWithOwner viewerPermission mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed autoMergeAllowed
            pullRequest(number: $number) {
              id number headRefOid state isDraft mergeStateStatus autoMergeRequest { mergeMethod } mergeQueueEntry { id }
            }
          }
        }
        """
        let (owner, name) = stack.repositoryParts
        let response: StackAccessResponse = try await stackGraphQL(query, [
            "-f", "owner=\(owner)", "-f", "name=\(name)", "-F", "number=\(stack.reference.number)",
        ])
        guard let repository = response.repository, let pullRequest = repository.pullRequest,
              repository.nameWithOwner.lowercased() == stack.reference.repository.slug,
              pullRequest.number == stack.reference.number, !pullRequest.id.isEmpty,
              GitHubPullRequestStack.Layer.isOID(shownHead),
              stack.selected.headOID == shownHead.lowercased(),
              pullRequest.headRefOid.lowercased() == shownHead.lowercased(),
              pullRequest.state == stack.selected.state.rawValue,
              stack.selected.isDraft.map({ $0 == pullRequest.isDraft }) ?? true else {
            throw GitHubStackError.changed
        }
        let methods: [GitHubStackMergeMethod] = GitHubStackMergeMethod.allCases.filter {
            switch $0 {
            case .merge: repository.mergeCommitAllowed
            case .squash: repository.squashMergeAllowed
            case .rebase: repository.rebaseMergeAllowed
            }
        }
        return GitHubStackAccess(
            nodeID: pullRequest.id, canWrite: Self.canWriteStackBranch(repository.viewerPermission),
            autoMergeAllowed: repository.autoMergeAllowed,
            immediatelyMergeable: ["CLEAN", "HAS_HOOKS", "UNSTABLE"].contains(pullRequest.mergeStateStatus),
            mergeMethods: methods, autoMergeArmed: pullRequest.autoMergeRequest != nil,
            isQueued: pullRequest.mergeQueueEntry != nil
        )
    }

    func runPullRequestStackAction(
        _ action: GitHubStackAction, stack: GitHubPullRequestStack, shownHead: String,
        requireCheckout: Bool = false, beforeWrite: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws -> GitHubStackActionResult {
        let coordinator = RunningGitHubStackActions.shared
        let key = RunningGitHubStackActions.Key(repository: stack.reference.repository, number: stack.number)
        return try await coordinator.perform(for: key) {
            if let ticket = await coordinator.ticket(for: key) {
                let response: StackMergeResponse = try await read(stackREST("GET", "\(ticket.endpoint)/\(ticket.uuid)"),
                                                                for: .pullRequests)
                guard response.status != .pending else { throw GitHubStackError.mergePending }
                await coordinator.setTicket(nil, for: key)
                throw GitHubStackError.changed
            }
            guard let fresh = try await pullRequestStack(for: stack.reference), stack.matches(fresh) else {
                throw GitHubStackError.changed
            }
            let access = try await pullRequestStackAccess(for: fresh, shownHead: shownHead)
            if requireCheckout { _ = try await repository(matching: fresh.reference.repository) }
            try await beforeWrite?()
            switch action {
            case .merge(let method):
                guard fresh.canMergeLayers, access.canMerge, access.mergeMethods.contains(method),
                      !access.autoMergeArmed else { throw GitHubStackError.unavailable }
                return try await mergeStack(fresh, method: method, key: key)
            case .enableAutoMerge(let method):
                guard fresh.canMergeLayers, access.canMerge, access.mergeMethods.contains(method),
                      access.autoMergeAllowed, !access.autoMergeArmed else { throw GitHubStackError.unavailable }
                if access.immediatelyMergeable {
                    return try await mergeStack(fresh, method: method, key: key)
                }
                try await setStackAutoMerge(access, stack: fresh, method: method)
                return .autoMergeEnabled
            case .cancelAutoMerge:
                guard fresh.selected.state == .open, access.canCancelAutoMerge else { throw GitHubStackError.unavailable }
                try await setStackAutoMerge(access, stack: fresh, method: nil)
                return .autoMergeCancelled
            case .rebase:
                guard fresh.canRebaseLayers, access.canRebase else { throw GitHubStackError.unavailable }
                try await rebaseStack(fresh)
                return .rebased
            }
        }
    }

    private func mergeStack(
        _ stack: GitHubPullRequestStack, method: GitHubStackMergeMethod, key: RunningGitHubStackActions.Key
    ) async throws -> GitHubStackActionResult {
        guard let oid = stack.selected.headOID else { throw GitHubStackError.changed }
        let coordinator = RunningGitHubStackActions.shared
        let endpoint = "repos/\(stack.reference.repository.slug)/pulls/\(stack.selected.number)/merge-async"
        var result: StackMergeResponse
        do {
            result = try await read(stackREST("PUT", endpoint) + [
                "-f", "merge_method=\(method.rawValue)", "-f", "merge_action=default", "-f", "sha=\(oid)",
            ], for: .pullRequests)
        } catch ReadError.invalidResponse {
            throw GitHubStackError.mergeUnconfirmed
        } catch ReadError.timedOut {
            throw GitHubStackError.mergeUnconfirmed
        }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(300)
        var delay = 1
        while result.status == .pending {
            guard let uuid = result.details.uuid, UUID(uuidString: uuid) != nil else {
                throw GitHubStackError.mergeUnconfirmed
            }
            await coordinator.setTicket(.init(endpoint: endpoint, uuid: uuid), for: key)
            guard clock.now < deadline else { throw GitHubStackError.mergePending }
            try await Task.sleep(for: .seconds(delay))
            do {
                result = try await read(stackREST("GET", "\(endpoint)/\(uuid)"), for: .pullRequests)
            } catch {
                throw GitHubStackError.mergePending
            }
            delay = min(delay * 2, 10)
        }
        await coordinator.setTicket(nil, for: key)
        switch result.status {
        case .merged: return .merged
        case .enqueued: return .enqueued
        case .failed: throw GitHubStackError.mergeRejected
        case .pending: throw GitHubStackError.mergePending
        }
    }

    private func setStackAutoMerge(
        _ access: GitHubStackAccess, stack: GitHubPullRequestStack, method: GitHubStackMergeMethod?
    ) async throws {
        let query: String
        let fields: [String]
        if let method {
            guard let head = stack.selected.headOID else { throw GitHubStackError.changed }
            query = """
            mutation EnableStackAutoMerge($id: ID!, $method: PullRequestMergeMethod!, $head: GitObjectID!) {
              enablePullRequestAutoMerge(input: {
                pullRequestId: $id, mergeMethod: $method, expectedHeadOid: $head, includeStack: true
              }) { pullRequest { id number } }
            }
            """
            fields = ["-f", "id=\(access.nodeID)", "-f", "method=\(method.rawValue.uppercased())", "-f", "head=\(head)"]
        } else {
            query = """
            mutation DisableStackAutoMerge($id: ID!) {
              disablePullRequestAutoMerge(input: { pullRequestId: $id, includeStack: true }) {
                pullRequest { id number }
              }
            }
            """
            fields = ["-f", "id=\(access.nodeID)"]
        }
        let response: StackAutoMergeResponse = try await stackGraphQL(query, fields)
        let pullRequest = method == nil ? response.disablePullRequestAutoMerge?.pullRequest
                                       : response.enablePullRequestAutoMerge?.pullRequest
        guard let pullRequest, pullRequest.id == access.nodeID, pullRequest.number == stack.selected.number else {
            throw GitHubStackError.invalidResponse
        }
    }

    static func canWriteStackBranch(_ permission: String?) -> Bool {
        ["ADMIN", "MAINTAIN", "WRITE"].contains(permission ?? "")
    }

    func stackGraphQL<Value: Decodable>(_ query: String, _ fields: [String]) async throws -> Value {
        let response: StackGraphQL<Value> = try await read(
            stackREST("POST", "graphql") + ["-f", "query=\(query)"] + fields, for: .pullRequests
        )
        return try response.value()
    }

    private func stackREST(_ method: String, _ endpoint: String) -> [String] {
        ["api", "--hostname", "github.com", "--method", method, endpoint]
    }
}

extension GitHubPullRequestStack {
    var repositoryParts: (String, String) {
        let parts = reference.repository.slug.split(separator: "/")
        return (String(parts[0]), String(parts[1]))
    }
}

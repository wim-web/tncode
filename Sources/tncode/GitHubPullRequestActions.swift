import Foundation

enum GitHubPullRequestMergeMethod: String, CaseIterable, Decodable, Sendable {
    case merge = "MERGE"
    case squash = "SQUASH"
    case rebase = "REBASE"
}

enum GitHubPullRequestUpdateMethod: String, Sendable {
    case merge = "MERGE"
    case rebase = "REBASE"
}

enum GitHubPullRequestAction: Hashable, Sendable {
    case merge(GitHubPullRequestMergeMethod)
    case enqueue, dequeue
    case enableAutoMerge(GitHubPullRequestMergeMethod)
    case disableAutoMerge
    case ready, draft
    case updateBranch(GitHubPullRequestUpdateMethod)
    case close, reopen, deleteBranch, revert
    case maintainerEdits(Bool)
    case approveWorkflows

    var requiresStandalonePullRequest: Bool {
        switch self {
        case .merge, .enqueue, .dequeue, .enableAutoMerge, .disableAutoMerge, .deleteBranch: true
        default: false
        }
    }
}

extension GitHubPullRequestMergeMethod {
    static func preferred(
        from allowed: [Self], current: Self?, repositoryDefault: Self?, lastSelected: Self
    ) -> Self? {
        [current, repositoryDefault, lastSelected].compactMap { $0 }.first(where: allowed.contains) ?? allowed.first
    }
}

enum GitHubPullRequestActionResult: Equatable, Sendable {
    case saved, merged, mergeQueued, mergeDequeued, autoMergeEnabled
    case branchUpdateRequested, branchAlreadyCurrent, branchDeleted
    case reverted(GitHubPullRequestReference)
    case workflowsApproved(Int)
}

enum GitHubPullRequestActionError: LocalizedError, Equatable {
    case changed, unavailable, inProgress, unconfirmed, unsafeWorkflowMatch
    case workflowApprovalInterrupted(Int, String)

    var errorDescription: String? {
        switch self {
        case .changed: String(localized: "The pull request changed on GitHub. Refresh and review it before trying again.")
        case .unavailable: String(localized: "This action is unavailable for your GitHub CLI account or the pull request’s current state.")
        case .inProgress: String(localized: "A GitHub action is already running for this pull request.")
        case .unconfirmed: String(localized: "GitHub did not confirm the action. Refresh and check the result before trying again.")
        case .unsafeWorkflowMatch: String(localized: "GitHub could not uniquely match these workflow runs to this pull request.")
        case .workflowApprovalInterrupted(let count, let reason):
            String(localized: "Approved \(count) workflow runs before GitHub stopped. \(reason)")
        }
    }
}

struct GitHubPullRequestLifecycle: Sendable {
    struct Repository: Decodable, Sendable {
        let viewerPermission: String?
        let mergeCommitAllowed: Bool
        let squashMergeAllowed: Bool
        let rebaseMergeAllowed: Bool
        let autoMergeAllowed: Bool
        let pullRequest: PullRequest

        static func canWrite(_ permission: String?) -> Bool {
            switch permission {
            case "ADMIN", "MAINTAIN", "WRITE": true
            default: false
            }
        }

        var canWrite: Bool { Self.canWrite(viewerPermission) }

        var mergeMethods: [GitHubPullRequestMergeMethod] {
            GitHubPullRequestMergeMethod.allCases.filter {
                switch $0 {
                case .merge: mergeCommitAllowed
                case .squash: squashMergeAllowed
                case .rebase: rebaseMergeAllowed
                }
            }
        }
    }

    struct PullRequest: Decodable, Sendable {
        struct AutoMerge: Decodable, Sendable {
            let mergeMethod: GitHubPullRequestMergeMethod
        }

        struct HeadRef: Decodable, Sendable {
            struct Target: Decodable, Sendable { let oid: String }
            let target: Target?
        }

        struct HeadRepository: Decodable, Sendable {
            struct DefaultBranch: Decodable, Sendable { let name: String }
            let id: String
            let nameWithOwner: String
            let viewerPermission: String?
            let defaultBranchRef: DefaultBranch?
        }

        struct Owner: Decodable, Sendable {
            let login: String
            let __typename: String
        }

        let id: String
        let url: String
        let state: String
        let isDraft: Bool
        let headRefOid: String
        let headRefName: String
        let baseRefName: String
        let mergeable: String
        let mergeStateStatus: String?
        let isMergeQueueEnabled: Bool
        let isInMergeQueue: Bool
        let autoMergeRequest: AutoMerge?
        let viewerCanClose: Bool
        let viewerCanReopen: Bool
        let viewerCanUpdate: Bool
        let viewerCanUpdateBranch: Bool
        let viewerDidAuthor: Bool
        let isCrossRepository: Bool
        let maintainerCanModify: Bool
        let headRef: HeadRef?
        let headRepository: HeadRepository?
        let headRepositoryOwner: Owner?

        var isOpen: Bool { state == "OPEN" }
        var hasConflicts: Bool { mergeable == "CONFLICTING" || mergeStateStatus == "DIRTY" }

        var canMergeNow: Bool {
            guard mergeable == "MERGEABLE", let mergeStateStatus else { return false }
            return ["CLEAN", "HAS_HOOKS", "UNSTABLE"].contains(mergeStateStatus)
        }

        var canEditMaintainerAccess: Bool {
            isOpen && isCrossRepository && viewerDidAuthor && headRepositoryOwner?.__typename == "User"
                && headRepository != nil && headRef != nil
        }

        var canDeleteBranch: Bool {
            guard state == "CLOSED" || state == "MERGED", let headRepository,
                  Repository.canWrite(headRepository.viewerPermission),
                  let defaultBranch = headRepository.defaultBranchRef?.name else { return false }
            return !headRefName.isEmpty && headRefName != defaultBranch && headRefName != baseRefName
                && headRef?.target?.oid == headRefOid
        }
    }

    let reference: GitHubPullRequestReference
    let repository: Repository

    var pullRequest: PullRequest { repository.pullRequest }
    var shouldCheckWorkflowRuns: Bool { repository.canWrite && pullRequest.isOpen && pullRequest.isCrossRepository }

    var actions: [GitHubPullRequestAction] {
        let pr = pullRequest
        var actions: [GitHubPullRequestAction] = []
        if pr.isOpen {
            if repository.canWrite {
                if pr.isInMergeQueue {
                    actions.append(.dequeue)
                } else if pr.autoMergeRequest != nil {
                    actions.append(.disableAutoMerge)
                }
                if !pr.isDraft, !pr.hasConflicts {
                    if pr.isMergeQueueEnabled {
                        if !pr.isInMergeQueue, pr.autoMergeRequest == nil { actions.append(.enqueue) }
                    } else if pr.canMergeNow {
                        actions += repository.mergeMethods.map(GitHubPullRequestAction.merge)
                    } else if pr.autoMergeRequest == nil, repository.autoMergeAllowed, pr.mergeable != "UNKNOWN" {
                        actions += repository.mergeMethods.map(GitHubPullRequestAction.enableAutoMerge)
                    }
                }
            }
            if pr.viewerCanUpdate { actions.append(pr.isDraft ? .ready : .draft) }
            if pr.viewerCanClose { actions.append(.close) }
            if pr.viewerCanUpdateBranch, !pr.hasConflicts {
                actions += [.updateBranch(.merge), .updateBranch(.rebase)]
            }
            if pr.canEditMaintainerAccess { actions.append(.maintainerEdits(!pr.maintainerCanModify)) }
        } else {
            if pr.state == "CLOSED", pr.viewerCanReopen { actions.append(.reopen) }
            if pr.state == "MERGED", repository.canWrite { actions.append(.revert) }
            if pr.canDeleteBranch { actions.append(.deleteBranch) }
        }
        return actions
    }

    func matches(_ details: GitHubPullRequestDetails) -> Bool {
        reference == details.reference && pullRequest.headRefOid == details.headOID
            && pullRequest.headRefName == details.headRef && pullRequest.baseRefName == details.baseRef
            && pullRequest.state == details.pullRequest.state && pullRequest.isDraft == details.pullRequest.isDraft
    }

    func hasSameRevision(as observed: Self) -> Bool {
        let pr = pullRequest
        let previous = observed.pullRequest
        return pr.id == previous.id && pr.headRefOid == previous.headRefOid
            && pr.headRefName == previous.headRefName && pr.baseRefName == previous.baseRefName
            && pr.state == previous.state && pr.isDraft == previous.isDraft
            && pr.isMergeQueueEnabled == previous.isMergeQueueEnabled
            && pr.isInMergeQueue == previous.isInMergeQueue
            && pr.autoMergeRequest?.mergeMethod == previous.autoMergeRequest?.mergeMethod
            && pr.isCrossRepository == previous.isCrossRepository
            && pr.headRepository?.id == previous.headRepository?.id
    }
}

private actor GitHubPullRequestActionLock {
    static let shared = GitHubPullRequestActionLock()
    private var active: Set<GitHubPullRequestReference> = []

    func run(
        for reference: GitHubPullRequestReference,
        _ operation: @Sendable () async throws -> GitHubPullRequestActionResult
    ) async throws -> GitHubPullRequestActionResult {
        guard active.insert(reference).inserted else { throw GitHubPullRequestActionError.inProgress }
        defer { active.remove(reference) }
        return try await operation()
    }
}

extension GitHubReader {
    func pullRequestLifecycle(for reference: GitHubPullRequestReference) async throws -> GitHubPullRequestLifecycle {
        struct Response: Decodable {
            let repository: GitHubPullRequestLifecycle.Repository?
        }
        let response: Response = try await pullRequestGraphQL(
            """
            query PullRequestLifecycle($owner: String!, $name: String!, $number: Int!) {
              repository(owner: $owner, name: $name) {
                viewerPermission mergeCommitAllowed squashMergeAllowed rebaseMergeAllowed autoMergeAllowed
                pullRequest(number: $number) {
                  id url state isDraft headRefOid headRefName baseRefName
                  mergeable mergeStateStatus isMergeQueueEnabled isInMergeQueue autoMergeRequest { mergeMethod }
                  viewerCanClose viewerCanReopen viewerCanUpdate viewerCanUpdateBranch
                  viewerDidAuthor isCrossRepository maintainerCanModify
                  headRef { target { oid } }
                  headRepository { id nameWithOwner viewerPermission defaultBranchRef { name } }
                  headRepositoryOwner { login __typename }
                }
              }
            }
            """,
            arguments: reference.graphQLArguments
        )
        guard let repository = response.repository,
              GitHubPullRequestReference(url: repository.pullRequest.url) == reference,
              !repository.pullRequest.id.isEmpty, !repository.pullRequest.headRefOid.isEmpty else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        return GitHubPullRequestLifecycle(reference: reference, repository: repository)
    }

    func performPullRequestAction(
        _ action: GitHubPullRequestAction, on observed: GitHubPullRequestLifecycle, workflowRunIDs: [Int] = [],
        requireCheckout: Bool = false, beforeWrite: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws -> GitHubPullRequestActionResult {
        try await GitHubPullRequestActionLock.shared.run(for: observed.reference) {
            let current = try await self.pullRequestLifecycle(for: observed.reference)
            guard current.hasSameRevision(as: observed) else { throw GitHubPullRequestActionError.changed }
            if action == .approveWorkflows {
                guard current.shouldCheckWorkflowRuns else { throw GitHubPullRequestActionError.unavailable }
                return try await self.approvePullRequestWorkflows(workflowRunIDs, on: current, beforeWrite: beforeWrite)
            }
            guard current.actions.contains(action) else {
                if action == .deleteBranch && current.pullRequest.headRef?.target?.oid
                    != observed.pullRequest.headRef?.target?.oid {
                    throw GitHubPullRequestActionError.changed
                }
                throw GitHubPullRequestActionError.unavailable
            }
            if case .updateBranch = action, try await self.pullRequestBranchIsCurrent(current) {
                return .branchAlreadyCurrent
            }
            if requireCheckout { _ = try await self.repository(matching: current.reference.repository) }
            try await beforeWrite?()
            return try await self.writePullRequestAction(action, on: current)
        }
    }

    private func writePullRequestAction(
        _ action: GitHubPullRequestAction, on lifecycle: GitHubPullRequestLifecycle
    ) async throws -> GitHubPullRequestActionResult {
        let pr = lifecycle.pullRequest
        switch action {
        case .merge(let method), .enableAutoMerge(let method):
            let operation = action == .merge(method) ? "mergePullRequest" : "enablePullRequestAutoMerge"
            let target = try await pullRequestMutation(
                operation, id: pr.id, variables: ", $head: GitObjectID!, $method: PullRequestMergeMethod!",
                input: ", expectedHeadOid: $head, mergeMethod: $method",
                arguments: ["-f", "head=\(pr.headRefOid)", "-f", "method=\(method.rawValue)"]
            )
            if target.state == "MERGED" { return .merged }
            guard action == .enableAutoMerge(method), target.autoMergeRequest?.mergeMethod == method else {
                throw GitHubPullRequestActionError.unconfirmed
            }
            return .autoMergeEnabled
        case .enqueue:
            let target = try await pullRequestMutation(
                "enablePullRequestAutoMerge", id: pr.id, variables: ", $head: GitObjectID!",
                input: ", expectedHeadOid: $head", arguments: ["-f", "head=\(pr.headRefOid)"]
            )
            if target.state == "MERGED" { return .merged }
            guard target.autoMergeRequest != nil || target.isInMergeQueue else {
                throw GitHubPullRequestActionError.unconfirmed
            }
            return .mergeQueued
        case .dequeue:
            try await dequeuePullRequest(pr)
            return .mergeDequeued
        case .disableAutoMerge:
            let target = try await pullRequestMutation("disablePullRequestAutoMerge", id: pr.id)
            guard target.autoMergeRequest == nil else { throw GitHubPullRequestActionError.unconfirmed }
        case .ready, .draft:
            let operation = action == .ready ? "markPullRequestReadyForReview" : "convertPullRequestToDraft"
            let target = try await pullRequestMutation(operation, id: pr.id)
            guard target.state == "OPEN", target.isDraft == (action == .draft) else {
                throw GitHubPullRequestActionError.unconfirmed
            }
        case .updateBranch(let method):
            _ = try await pullRequestMutation(
                "updatePullRequestBranch", id: pr.id,
                variables: ", $head: GitObjectID!, $method: PullRequestBranchUpdateMethod!",
                input: ", expectedHeadOid: $head, updateMethod: $method",
                arguments: ["-f", "head=\(pr.headRefOid)", "-f", "method=\(method.rawValue)"]
            )
            return .branchUpdateRequested
        case .close, .reopen:
            let operation = action == .close ? "closePullRequest" : "reopenPullRequest"
            let target = try await pullRequestMutation(operation, id: pr.id)
            guard target.state == (action == .close ? "CLOSED" : "OPEN") else {
                throw GitHubPullRequestActionError.unconfirmed
            }
        case .deleteBranch:
            try await deletePullRequestBranch(pr)
            return .branchDeleted
        case .revert:
            let target = try await pullRequestMutation("revertPullRequest", id: pr.id, createsRevert: true)
            guard let reference = GitHubPullRequestReference(url: target.url),
                  reference.repository == lifecycle.reference.repository, reference != lifecycle.reference else {
                throw GitHubPullRequestActionError.unconfirmed
            }
            return .reverted(reference)
        case .maintainerEdits(let value):
            let target = try await pullRequestMutation(
                "updatePullRequest", id: pr.id, variables: ", $allow: Boolean!",
                input: ", maintainerCanModify: $allow", arguments: ["-F", "allow=\(value)"]
            )
            guard target.maintainerCanModify == value else { throw GitHubPullRequestActionError.unconfirmed }
        case .approveWorkflows:
            throw GitHubPullRequestActionError.unavailable
        }
        return .saved
    }

    private func pullRequestBranchIsCurrent(_ lifecycle: GitHubPullRequestLifecycle) async throws -> Bool {
        struct Response: Decodable {
            struct Repository: Decodable {
                struct PullRequest: Decodable {
                    struct Base: Decodable {
                        struct Comparison: Decodable { let behindBy: Int }
                        let compare: Comparison?
                    }
                    let headRefOid: String
                    let baseRefName: String
                    let baseRef: Base?
                }
                let pullRequest: PullRequest?
            }
            let repository: Repository?
        }
        let reference = lifecycle.reference
        let result: Response = try await pullRequestGraphQL(
            """
            query PullRequestBranchComparison($owner: String!, $name: String!, $number: Int!, $head: String!) {
              repository(owner: $owner, name: $name) {
                pullRequest(number: $number) {
                  headRefOid baseRefName
                  baseRef { compare(headRef: $head) { behindBy } }
                }
              }
            }
            """,
            arguments: reference.graphQLArguments + ["-f", "head=refs/pull/\(reference.number)/head"],
            partialRead: .baseComparison
        )
        guard let pr = result.repository?.pullRequest, pr.headRefOid == lifecycle.pullRequest.headRefOid,
              pr.baseRefName == lifecycle.pullRequest.baseRefName else { throw GitHubPullRequestActionError.changed }
        return pr.baseRef?.compare?.behindBy == 0
    }

    private func deletePullRequestBranch(_ pr: GitHubPullRequestLifecycle.PullRequest) async throws {
        struct Response: Decodable {
            struct Action: Decodable { let clientMutationId: String? }
            let action: Action?
        }
        guard let repository = pr.headRepository, pr.canDeleteBranch else {
            throw GitHubPullRequestActionError.unavailable
        }
        let requestID = UUID().uuidString
        let response: Response = try await pullRequestGraphQL(
            """
            mutation DeletePullRequestBranch($repository: ID!, $ref: GitRefname!, $head: GitObjectID!, $request: String!) {
              action: updateRefs(input: {
                repositoryId: $repository, clientMutationId: $request,
                refUpdates: [{ name: $ref, beforeOid: $head, afterOid: "0000000000000000000000000000000000000000" }]
              }) { clientMutationId }
            }
            """,
            arguments: ["-f", "repository=\(repository.id)", "-f", "ref=refs/heads/\(pr.headRefName)",
                        "-f", "head=\(pr.headRefOid)", "-f", "request=\(requestID)"]
        )
        guard response.action?.clientMutationId == requestID else { throw GitHubPullRequestActionError.unconfirmed }
    }

    private struct MutationPullRequest: Decodable {
        let id: String
        let url: String
        let state: String
        let isDraft: Bool
        let isInMergeQueue: Bool
        let autoMergeRequest: GitHubPullRequestLifecycle.PullRequest.AutoMerge?
        let maintainerCanModify: Bool
    }

    private func pullRequestMutation(
        _ operation: String, id: String, variables: String = "", input: String = "",
        arguments: [String] = [], createsRevert: Bool = false
    ) async throws -> MutationPullRequest {
        struct Response: Decodable {
            struct Action: Decodable { let target: MutationPullRequest? }
            let action: Action?
        }
        let target = createsRevert ? "revertPullRequest" : "pullRequest"
        let response: Response = try await pullRequestGraphQL(
            """
            mutation PullRequestLifecycleAction($id: ID!\(variables)) {
              action: \(operation)(input: { pullRequestId: $id\(input) }) {
                target: \(target) { id url state isDraft isInMergeQueue maintainerCanModify autoMergeRequest { mergeMethod } }
              }
            }
            """,
            arguments: ["-f", "id=\(id)"] + arguments
        )
        guard let result = response.action?.target, createsRevert || result.id == id else {
            throw GitHubPullRequestActionError.unconfirmed
        }
        return result
    }

    private func dequeuePullRequest(_ pr: GitHubPullRequestLifecycle.PullRequest) async throws {
        struct Response: Decodable {
            struct Action: Decodable { let clientMutationId: String? }
            let action: Action?
        }
        let requestID = UUID().uuidString
        let result: Response = try await pullRequestGraphQL(
            """
            mutation DequeuePullRequest($id: ID!, $request: String!) {
              action: dequeuePullRequest(input: { id: $id, clientMutationId: $request }) { clientMutationId }
            }
            """,
            arguments: ["-f", "id=\(pr.id)", "-f", "request=\(requestID)"]
        )
        guard result.action?.clientMutationId == requestID else { throw GitHubPullRequestActionError.unconfirmed }
    }

    func pullRequestGraphQL<Value: Decodable>(_ query: String, arguments: [String],
                                              partialRead: GitHubPartialRead? = nil) async throws -> Value {
        let envelope: GitHubPullRequestGraphQLResponse<Value> = try await read(
            ["api", "graphql", "--hostname", "github.com", "-f", "query=\(query)"] + arguments,
            for: .pullRequests, reportCommandFailure: true, partialRead: partialRead
        )
        if let message = envelope.errors?.first?.message, !message.isEmpty {
            throw ReadError.commandRejected(String(message.prefix(600)))
        }
        guard let data = envelope.data else { throw GitHubPullRequestActionError.unconfirmed }
        return data
    }
}

private struct GitHubPullRequestGraphQLResponse<Data: Decodable>: Decodable {
    struct Problem: Decodable { let message: String }
    let data: Data?
    let errors: [Problem]?
}

extension GitHubPullRequestReference {
    var graphQLArguments: [String] {
        let parts = repository.slug.split(separator: "/")
        return ["-f", "owner=\(parts[0])", "-f", "name=\(parts[1])", "-F", "number=\(number)"]
    }
}

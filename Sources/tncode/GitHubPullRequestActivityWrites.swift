import CryptoKit
import Foundation

enum GitHubPullRequestReviewVerdict: String, Codable, CaseIterable, Identifiable, Sendable {
    case comment = "COMMENT"
    case approve = "APPROVE"
    case requestChanges = "REQUEST_CHANGES"

    var id: Self { self }

    var label: String {
        switch self {
        case .comment: String(localized: "Comment")
        case .approve: String(localized: "Approve")
        case .requestChanges: String(localized: "Request changes")
        }
    }

    fileprivate var acknowledgementState: String {
        switch self {
        case .comment: "COMMENTED"
        case .approve: "APPROVED"
        case .requestChanges: "CHANGES_REQUESTED"
        }
    }
}

enum GitHubPullRequestActivityChange: Sendable {
    typealias Comment = GitHubPullRequestActivity.Comment
    typealias Reaction = GitHubPullRequestActivity.Reaction

    case comment(String)
    case edit(id: String, kind: Comment.Kind, body: String)
    case reply(threadID: String, body: String)
    case setResolved(threadID: String, resolved: Bool)
    case setReaction(id: String, reaction: Reaction, selected: Bool)

    fileprivate var subjectID: String? {
        switch self {
        case .comment: nil
        case .edit(let id, _, _), .setReaction(let id, _, _): id
        case .reply(let id, _), .setResolved(let id, _): id
        }
    }

    fileprivate var subjectFields: String {
        switch self {
        case .comment:
            ""
        case .edit, .setReaction:
            """
            ... on IssueComment {
              issueParent: pullRequest { id }
              body viewerCanUpdate viewerCanReact \(GitHubReader.activityReactions)
            }
            ... on PullRequestReview {
              parent: pullRequest { id }
              body viewerCanUpdate viewerCanReact \(GitHubReader.activityReactions)
            }
            ... on PullRequestReviewComment {
              parent: pullRequest { id }
              body viewerCanUpdate viewerCanReact \(GitHubReader.activityReactions)
            }
            ... on PullRequest {
              viewerCanReact \(GitHubReader.activityReactions)
            }
            """
        case .reply, .setResolved:
            """
            ... on PullRequestReviewThread {
              parent: pullRequest { id }
              \(GitHubReader.activityThreadFields)
            }
            """
        }
    }

    fileprivate func mutation(subject: PullRequestActivityResponse.Subject?,
                              target: GitHubPullRequestActivityTarget) throws -> ActivityMutation? {
        switch self {
        case .comment(let body):
            try validateComment(body)
            guard target.canDiscuss else { throw GitHubPullRequestActivityError.permissionDenied }
            return ActivityMutation(
                name: "addComment", result: "commentEdge { node { id issueParent: pullRequest { id } } }",
                input: "subjectId: $id, body: $body", id: target.id, body: body, append: true
            )
        case .edit(let id, let kind, let body):
            try validateComment(body)
            guard subject?.kind == kind.rawValue, subject?.viewerCanUpdate == true else {
                throw GitHubPullRequestActivityError.permissionDenied
            }
            guard subject?.body != body else { return nil }
            switch kind {
            case .discussion:
                return ActivityMutation(
                    name: "updateIssueComment", result: "result: issueComment { id issueParent: pullRequest { id } }",
                    input: "id: $id, body: $body", id: id, body: body, expectedID: id
                )
            case .inline:
                return ActivityMutation(
                    name: "updatePullRequestReviewComment",
                    result: "result: pullRequestReviewComment { id parent: pullRequest { id } }",
                    input: "pullRequestReviewCommentId: $id, body: $body", id: id, body: body, expectedID: id
                )
            case .review:
                return ActivityMutation(
                    name: "updatePullRequestReview", result: "result: pullRequestReview { id parent: pullRequest { id } }",
                    input: "pullRequestReviewId: $id, body: $body", id: id, body: body, expectedID: id
                )
            }
        case .reply(let id, let body):
            try validateComment(body)
            guard subject?.kind == "PullRequestReviewThread", subject?.viewerCanReply == true else {
                throw GitHubPullRequestActivityError.permissionDenied
            }
            return ActivityMutation(
                name: "addPullRequestReviewThreadReply", result: "result: comment { id parent: pullRequest { id } }",
                input: "pullRequestReviewThreadId: $id, body: $body", id: id, body: body, append: true
            )
        case .setResolved(let id, let resolved):
            guard subject?.kind == "PullRequestReviewThread" else { throw GitHubPullRequestActivityError.selectionChanged }
            guard subject?.isResolved != resolved else { return nil }
            guard (resolved ? subject?.viewerCanResolve : subject?.viewerCanUnresolve) == true else {
                throw GitHubPullRequestActivityError.permissionDenied
            }
            return ActivityMutation(
                name: resolved ? "resolveReviewThread" : "unresolveReviewThread",
                result: "result: thread { id isResolved parent: pullRequest { id } }",
                input: "threadId: $id", id: id, expectedID: id, resolved: resolved
            )
        case .setReaction(let id, let reaction, let selected):
            guard subject?.viewerCanReact == true else { throw GitHubPullRequestActivityError.permissionDenied }
            let reacted = subject?.reactionGroups?.contains { $0.content == reaction && $0.viewerHasReacted } == true
            guard reacted != selected else { return nil }
            return ActivityMutation(
                name: selected ? "addReaction" : "removeReaction", result: "result: subject { ... on Node { id } }",
                input: "subjectId: $id, content: $content", id: id, reaction: reaction, expectedID: id
            )
        }
    }
}

private struct ActivityMutation {
    let name: String
    let result: String
    let input: String
    let id: String
    var body: String?
    var reaction: GitHubPullRequestActivity.Reaction?
    var expectedID: String?
    var resolved: Bool?
    var append = false

    var query: String {
        var declaration = "$id: ID!"
        if body != nil { declaration += ", $body: String!" }
        if reaction != nil { declaration += ", $content: ReactionContent!" }
        return "mutation PullRequestActivityWrite(\(declaration)) { payload: \(name)(input: { \(input) }) { \(result) } }"
    }

    var variables: [String: String] {
        var fields = ["id": id]
        fields["body"] = body
        fields["content"] = reaction?.rawValue
        return fields
    }
}

private struct ActivityMutationResponse: Decodable {
    struct Payload: Decodable {
        struct Result: Decodable {
            let id: String
            let parent: PullRequestActivityNodeID?
            let issueParent: PullRequestActivityNodeID?
            let isResolved: Bool?
        }

        struct Edge: Decodable { let node: Result? }
        let result: Result?
        let commentEdge: Edge?
    }

    let payload: Payload?
}

private struct ReviewSubmission: Encodable {
    struct LineComment: Encodable {
        let path: String
        let line: Int
        let side: PullRequestLineComment.Side
        let startLine: Int?
        let startSide: PullRequestLineComment.Side?
        let body: String

        init(_ comment: PullRequestLineComment, headOID: String) throws {
            guard comment.headOID == headOID else { throw GitHubPullRequestActivityError.headChanged }
            try validateComment(comment.body)
            let components = comment.path.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
                  !comment.path.utf8.contains(0), comment.line > 0,
                  (comment.startLine == nil) == (comment.startSide == nil) else {
                throw GitHubPullRequestActivityError.invalidRange
            }
            if let startLine = comment.startLine {
                guard startLine > 0, startLine <= comment.line, comment.startSide == comment.side else {
                    throw GitHubPullRequestActivityError.invalidRange
                }
            }
            path = comment.path
            line = comment.line
            side = comment.side
            startLine = comment.startLine == comment.line ? nil : comment.startLine
            startSide = startLine == nil ? nil : comment.startSide
            body = comment.body
        }

        private enum CodingKeys: String, CodingKey {
            case path, line, side, body
            case startLine = "start_line"
            case startSide = "start_side"
        }
    }

    let commitID: String
    let event: GitHubPullRequestReviewVerdict
    let body: String
    let comments: [LineComment]

    private enum CodingKeys: String, CodingKey {
        case commitID = "commit_id"
        case event, body, comments
    }
}

private struct ReviewSubmissionResponse: Decodable {
    struct User: Decodable {
        let nodeID: String
        private enum CodingKeys: String, CodingKey { case nodeID = "node_id" }
    }

    let id: Int
    let user: User
    let state: String
    let commitID: String
    let htmlURL: String

    private enum CodingKeys: String, CodingKey {
        case id, user, state
        case commitID = "commit_id"
        case htmlURL = "html_url"
    }
}

private func validateComment(_ body: String) throws {
    guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, body.utf16.count <= 65_536 else {
        throw GitHubPullRequestActivityError.invalidComment
    }
}

extension GitHubReader {
    @MainActor
    func writePullRequestActivity(_ change: GitHubPullRequestActivityChange, details: GitHubPullRequestDetails,
                                  expected target: GitHubPullRequestActivityTarget,
                                  receipts: UserDefaults = .standard,
                                  requireCheckout: Bool = false, beforeWrite: (@MainActor () throws -> Void)? = nil) async throws {
        let response = try await readActivity(
            "PullRequestActivitySubject", details: details, subjectID: change.subjectID, subjectFields: change.subjectFields
        )
        let current = try response.validate(in: details, against: target)
        let subject = response.node
        if let id = change.subjectID {
            guard !id.isEmpty, let subject, subject.id == id,
                  (subject.kind == "PullRequest" ? subject.id : (subject.parent ?? subject.issueParent)?.id) == current.id else {
                throw GitHubPullRequestActivityError.selectionChanged
            }
        }
        guard let mutation = try change.mutation(subject: subject, target: current) else { return }
        var receipt: String?
        if mutation.append {
            let data = try JSONSerialization.data(withJSONObject: mutation.variables, options: [.sortedKeys])
            receipt = Self.activityReceiptKey(mutation.name, target: current, data: data)
        }
        if requireCheckout { _ = try await repository(matching: current.reference.repository) }
        try await performActivityWrite(receipt: receipt, receipts: receipts, beforeWrite: beforeWrite) { authorize in
            let acknowledgement: ActivityMutationResponse = try await activityGraphQL(
                mutation.query, variables: mutation.variables, beforeWrite: authorize
            )
            guard let result = acknowledgement.payload?.result ?? acknowledgement.payload?.commentEdge?.node,
                  !result.id.isEmpty,
                  mutation.expectedID.map({ $0 == result.id }) ?? true,
                  mutation.resolved.map({ $0 == result.isResolved }) ?? true,
                  mutation.reaction != nil || (result.parent ?? result.issueParent)?.id == current.id else {
                throw GitHubPullRequestActivityError.acknowledgementLost
            }
        }
    }

    @MainActor
    func submitPullRequestReview(_ verdict: GitHubPullRequestReviewVerdict, body: String, comments: [PullRequestLineComment],
                                 details: GitHubPullRequestDetails, expected target: GitHubPullRequestActivityTarget,
                                 receipts: UserDefaults = .standard,
                                  requireCheckout: Bool = false, beforeWrite: (@MainActor () throws -> Void)? = nil) async throws {
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : body
        guard body.utf16.count <= 65_536 else { throw GitHubPullRequestActivityError.invalidComment }
        guard verdict == .approve || !body.isEmpty || (verdict == .comment && !comments.isEmpty) else {
            throw GitHubPullRequestActivityError.emptyReview
        }
        guard details.headOID.wholeMatch(of: #/[0-9a-fA-F]{40}/#) != nil else {
            throw GitHubPullRequestActivityError.headChanged
        }
        let submission = try ReviewSubmission(
            commitID: details.headOID, event: verdict, body: body,
            comments: comments.map { try ReviewSubmission.LineComment($0, headOID: details.headOID) }
        )
        let response = try await readActivity("PullRequestActivityTarget", details: details)
        let current = try response.validate(in: details, against: target)
        guard current.allows(verdict) else { throw GitHubPullRequestActivityError.permissionDenied }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(submission)
        let reference = current.reference
        let endpoint = "repos/\(reference.repository.slug)/pulls/\(reference.number)/reviews"
        let receipt = Self.activityReceiptKey("review", target: current, data: data)
        if requireCheckout { _ = try await repository(matching: current.reference.repository) }
        try await performActivityWrite(receipt: receipt, receipts: receipts, beforeWrite: beforeWrite) { authorize in
            let acknowledgement: ReviewSubmissionResponse = try decodeActivity(
                try await activityAPI(endpoint, data: data, beforeWrite: authorize)
            )
            guard acknowledgement.id > 0, acknowledgement.user.nodeID == current.viewerID,
                  acknowledgement.state == verdict.acknowledgementState, acknowledgement.commitID == current.headOID,
                  GitHubPullRequestReference(url: acknowledgement.htmlURL) == current.reference,
                  URLComponents(string: acknowledgement.htmlURL)?.fragment == "pullrequestreview-\(acknowledgement.id)" else {
                throw GitHubPullRequestActivityError.acknowledgementLost
            }
        }
    }

    private static func activityReceiptKey(_ operation: String, target: GitHubPullRequestActivityTarget, data: Data) -> String {
        let prefix = [target.reference.url.absoluteString, target.id, target.viewerID, operation].joined(separator: "\n")
        let digest = SHA256.hash(data: Data(prefix.utf8) + data).map { String(format: "%02x", $0) }.joined()
        return "tncode.pullRequest.unconfirmed.\(digest)"
    }

    @MainActor
    private func performActivityWrite(receipt: String?, receipts: UserDefaults, beforeWrite: (@MainActor () throws -> Void)?,
                                      send: (@escaping @MainActor () throws -> Void) async throws -> Void) async throws {
        var started = false
        do {
            try await send {
                try Task.checkCancellation()
                try beforeWrite?()
                if let receipt {
                    guard !receipts.bool(forKey: receipt) else { throw GitHubPullRequestActivityError.acknowledgementLost }
                    receipts.set(true, forKey: receipt)
                }
                started = true
            }
            if let receipt { receipts.removeObject(forKey: receipt) }
        } catch let error as ReadError {
            switch error {
            case .cliUnavailable, .launchFailed, .accessDenied, .authentication, .notFound, .gone, .issueValidation:
                if started, let receipt { receipts.removeObject(forKey: receipt) }
                if case .issueValidation = error { throw GitHubPullRequestActivityError.rejected }
                throw error
            default:
                throw started ? GitHubPullRequestActivityError.acknowledgementLost : error
            }
        } catch {
            throw started ? GitHubPullRequestActivityError.acknowledgementLost : error
        }
    }
}

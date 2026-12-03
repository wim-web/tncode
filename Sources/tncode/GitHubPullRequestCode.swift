import CryptoKit
import Foundation

struct GitHubPullRequestCodeRevision: Equatable, Sendable {
    let reference: GitHubPullRequestReference
    let revision: GitHubPullRequestFileRevision

    fileprivate init(reference: GitHubPullRequestReference, revision: GitHubPullRequestFileRevision) {
        self.reference = reference
        self.revision = revision
    }

    var head: String { revision.head.sha }
    var base: String { revision.base.sha }
    fileprivate var endpoint: String { "repos/\(reference.repository.slug)/pulls/\(reference.number)" }
}

struct GitHubPullRequestCodeCommit: Identifiable, Sendable {
    fileprivate let revision: GitHubPullRequestCodeRevision
    let id: String
    let title: String
}

struct GitHubPullRequestCodePage: Sendable {
    let files: [GitHubPullRequestFile]
    let nextPage: Int?
    let total: Int?
}

struct GitHubPullRequestViewedFiles: Sendable {
    enum State: String, Decodable, Sendable {
        case viewed = "VIEWED"
        case unviewed = "UNVIEWED"
        case dismissed = "DISMISSED"
    }

    fileprivate let pullRequestID: String
    fileprivate let revision: GitHubPullRequestCodeRevision
    var files: [String: State]
    let partial: Bool
}

struct GitHubPullRequestCodeThread: Decodable, Identifiable, Sendable {
    struct Comment: Decodable, Identifiable, Sendable {
        let id: String
        let body: String
        let author: GitHubAuthor?
        let url: URL?

        func discussionURL(in reference: GitHubPullRequestReference) -> URL? {
            guard let url, GitHubPullRequestReference.webLink(url.absoluteString)?.reference == reference,
                  let fragment = url.fragment, fragment.wholeMatch(of: #/(?:discussion_r|r)[0-9]+/#) != nil,
                  var target = URLComponents(url: reference.url, resolvingAgainstBaseURL: false) else { return nil }
            target.fragment = fragment
            return target.url
        }
    }

    let id: String
    let path: String
    let line: Int?
    let diffSide: PullRequestLineComment.Side
    let isOutdated: Bool
    let isResolved: Bool
    let comments: GitHubCodeConnection<Comment>

    var anchor: PullRequestDiff.LineAddress? {
        guard !isOutdated, let line, line > 0 else { return nil }
        return PullRequestDiff.LineAddress(side: diffSide, number: line)
    }
}

struct GitHubCodeConnection<Node: Decodable & Sendable>: Decodable, Sendable {
    struct PageInfo: Decodable, Sendable {
        let hasNextPage: Bool
        let endCursor: String?
    }

    let nodes: [Node?]
    let pageInfo: PageInfo
}

extension GitHubReader {
    func pullRequestCodeRevision(in details: GitHubPullRequestDetails) async throws -> GitHubPullRequestCodeRevision {
        let revision: GitHubPullRequestFileRevision
        if let base = details.baseOID, let count = details.changedFiles {
            guard count >= 0 else { throw ReadError.invalidResponse(.pullRequests) }
            revision = GitHubPullRequestFileRevision(number: details.reference.number, htmlURL: details.url.absoluteString,
                                                      head: .init(sha: details.headOID), base: .init(sha: base), changedFiles: count)
        } else {
            revision = try await pullRequestRemoteCodeReader().fileRevision(for: details.reference)
            guard revision.head.sha == details.headOID,
                  details.baseOID.map({ $0 == revision.base.sha }) ?? true,
                  details.changedFiles.map({ $0 == revision.changedFiles }) ?? true else {
                throw GitHubPullRequestFilesError.revisionChanged
            }
        }
        guard Self.isCodeCommit(revision.head.sha), Self.isCodeCommit(revision.base.sha) else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        return GitHubPullRequestCodeRevision(reference: details.reference, revision: revision)
    }

    func firstPullRequestCodePage(in details: GitHubPullRequestDetails) async throws
        -> (GitHubPullRequestCodeRevision, GitHubPullRequestCodePage) {
        let revision = try await pullRequestCodeRevision(in: details)
        let page = try await readCodeFiles(in: revision, commit: nil, page: 1)
        return (revision, page)
    }

    func validatePullRequestCodeRevision(_ snapshot: GitHubPullRequestCodeRevision) async throws {
        let current = try await pullRequestRemoteCodeReader().fileRevision(for: snapshot.reference)
        guard current.head.sha == snapshot.head, current.base.sha == snapshot.base,
              current.changedFiles == snapshot.revision.changedFiles else { throw GitHubPullRequestFilesError.revisionChanged }
    }

    func pullRequestCodeFiles(
        in snapshot: GitHubPullRequestCodeRevision, commit: GitHubPullRequestCodeCommit?, page: Int
    ) async throws -> GitHubPullRequestCodePage {
        try await validatePullRequestCodeRevision(snapshot)
        return try await readCodeFiles(in: snapshot, commit: commit, page: page)
    }

    private func readCodeFiles(
        in snapshot: GitHubPullRequestCodeRevision, commit: GitHubPullRequestCodeCommit?, page: Int
    ) async throws -> GitHubPullRequestCodePage {
        let endpoint = try codeEndpoint(snapshot, commit: commit)
        let pageSize = GitHubPullRequestFilePage.pageSize
        let limit = GitHubPullRequestFilePage.fileLimit
        guard page > 0, page <= limit / pageSize else { throw ReadError.invalidResponse(.pullRequests) }

        let remote = pullRequestRemoteCodeReader()
        let total = commit == nil ? snapshot.revision.changedFiles : nil
        let remaining = min(total ?? limit, limit) - (page - 1) * pageSize
        guard remaining >= 0 else { throw ReadError.invalidResponse(.pullRequests) }
        let files: [GitHubPullRequestFile]
        if remaining == 0 {
            files = []
        } else if let commit {
            let result: CodeCommitFiles = try await remote.read(
                ["api", "\(endpoint)?per_page=\(pageSize)&page=\(page)", "--hostname", "github.com",
                 "--method", "GET", "--jq", "{sha, files: (.files | \(GitHubPullRequestFile.projection))}"],
                for: .pullRequests
            )
            guard result.sha == commit.id else { throw ReadError.invalidResponse(.pullRequests) }
            files = result.files
        } else {
            files = try await remote.pullRequestFilesPage(for: snapshot.reference, page: page)
        }
        guard files.count <= min(pageSize, remaining),
              files.allSatisfy({ Self.isCodePath($0.path) && $0.additions >= 0 && $0.deletions >= 0 }),
              Set(files.map(\.path)).count == files.count else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        try await validatePullRequestCodeRevision(snapshot)
        return GitHubPullRequestCodePage(
            files: files, nextPage: files.count == pageSize && files.count < remaining ? page + 1 : nil, total: total
        )
    }

    func retryPullRequestCodePatch(
        _ file: GitHubPullRequestFile, in snapshot: GitHubPullRequestCodeRevision, commit: GitHubPullRequestCodeCommit?
    ) async throws -> GitHubPullRequestFile.Patch {
        let endpoint = try codeEndpoint(snapshot, commit: commit)
        try await validatePullRequestCodeRevision(snapshot)
        let output = try await pullRequestRemoteCodeReader().capture(
            ["api", endpoint, "--hostname", "github.com", "--method", "GET", "-H", "Accept: application/vnd.github.diff"],
            for: .pullRequests, outputLimit: 8 * 1024 * 1024
        )
        try await validatePullRequestCodeRevision(snapshot)
        if output.truncated { return .tooLarge }
        return PullRequestDiff.patch(for: file, in: String(decoding: output.bytes, as: UTF8.self))
    }

    func pullRequestCodeContext(
        for file: GitHubPullRequestFile, diff: PullRequestDiff, in snapshot: GitHubPullRequestCodeRevision,
        commit: GitHubPullRequestCodeCommit?
    ) async throws -> PullRequestDiffContext {
        let endpoint = try codeEndpoint(snapshot, commit: commit)
        let oldPath = file.previousPath ?? file.path
        guard Self.isCodePath(oldPath), Self.isCodePath(file.path),
              file.status != "added", file.status != "removed" else {
            throw PullRequestDiffContextError.fileUnavailable
        }
        let lines = diff.hunks.lazy.flatMap(\.lines)
        guard diff.contextGaps() != nil, lines.count(where: { $0.kind == .addition }) == file.additions,
              lines.count(where: { $0.kind == .removal }) == file.deletions else {
            throw PullRequestDiffContextError.incompletePatch
        }

        try await validatePullRequestCodeRevision(snapshot)
        let remote = pullRequestRemoteCodeReader()
        let repository = snapshot.reference.repository.slug
        let newOID = commit?.id ?? snapshot.head
        let oldOID: String
        if let commit {
            let revision: CodeCommitParents = try await remote.read(
                ["api", endpoint, "--hostname", "github.com", "--method", "GET",
                 "--jq", "{sha, parents: [.parents[0]? | .sha // empty]}"], for: .pullRequests
            )
            guard revision.sha == commit.id, let parent = revision.parents.first, Self.isCodeCommit(parent) else {
                throw PullRequestDiffContextError.fileUnavailable
            }
            oldOID = parent
        } else {
            let comparison: CodeMergeBase = try await remote.read(
                ["api", "repos/\(repository)/compare/\(snapshot.base)...\(snapshot.head)?per_page=1&page=2",
                 "--hostname", "github.com", "--method", "GET", "--jq", "{mergeBase: .merge_base_commit.sha}"],
                for: .pullRequests
            )
            guard let mergeBase = comparison.mergeBase, Self.isCodeCommit(mergeBase) else {
                throw PullRequestDiffContextError.fileUnavailable
            }
            oldOID = mergeBase
        }
        let parts = repository.split(separator: "/", maxSplits: 1)
        let oldExpression = try Self.codeBlobExpression(oid: oldOID, path: oldPath)
        let newExpression = try Self.codeBlobExpression(oid: newOID, path: file.path)
        let query = """
            query($owner: String!, $name: String!) {
              repository(owner: $owner, name: $name) {
                nameWithOwner
                old: object(expression: \(oldExpression)) { ... on Blob { oid byteSize isBinary isTruncated text } }
                new: object(expression: \(newExpression)) { ... on Blob { oid byteSize isBinary isTruncated text } }
              }
            }
            """
        let files: CodeContextFiles
        do {
            files = try await remote.read(
                ["api", "graphql", "--hostname", "github.com", "-f", "query=\(query)",
                 "-f", "owner=\(parts[0])", "-f", "name=\(parts[1])",
                 "--jq", ".data.repository"], for: .pullRequests
            )
        } catch ReadError.responseTooLarge, ReadError.notFound(.pullRequests) {
            throw PullRequestDiffContextError.fileUnavailable
        }
        try await validatePullRequestCodeRevision(snapshot)
        guard GitHubRepository(nameWithOwner: files.nameWithOwner) == snapshot.reference.repository,
              let oldText = files.old?.verifiedText, let newText = files.new?.verifiedText else {
            throw PullRequestDiffContextError.fileUnavailable
        }
        return try PullRequestDiffContext(diff: diff, oldText: oldText, newText: newText)
    }

    private static func codeBlobExpression(oid: String, path: String) throws -> String {
        let quoted = try JSONEncoder().encode("\(oid):\(path)")
        // Process normalizes Unicode arguments on macOS. ASCII escapes preserve the Git path's bytes.
        return String(decoding: quoted, as: UTF8.self).utf16.map { unit in
            if unit < 128 { return String(UnicodeScalar(UInt8(unit))) }
            return String(format: "\\u%04x", unit)
        }.joined()
    }

    func pullRequestCodeCommits(in snapshot: GitHubPullRequestCodeRevision) async throws -> [GitHubPullRequestCodeCommit] {
        let pages: CodePages<CodeCommitNode> = try await readCodePages(
            snapshot, field: "commits", selection: "commit { oid messageHeadline }"
        )
        guard pages.nodes.allSatisfy({ Self.isCodeCommit($0.commit.oid) }) else {
            throw ReadError.invalidResponse(.pullRequests)
        }
        var seen = Set<String>()
        return pages.nodes.reversed().compactMap { node in
            guard seen.insert(node.commit.oid).inserted else { return nil }
            return GitHubPullRequestCodeCommit(revision: snapshot, id: node.commit.oid, title: node.commit.messageHeadline)
        }
    }

    func pullRequestCodeViewedFiles(in snapshot: GitHubPullRequestCodeRevision) async throws -> GitHubPullRequestViewedFiles {
        let pages: CodePages<CodeViewedFile> = try await readCodePages(
            snapshot, field: "files", selection: "path viewerViewedState"
        )
        let files = Dictionary(pages.nodes.map { ($0.path, $0.viewerViewedState) }, uniquingKeysWith: { _, last in last })
        return GitHubPullRequestViewedFiles(pullRequestID: pages.id, revision: snapshot, files: files, partial: pages.partial)
    }

    func pullRequestCodeThreads(in snapshot: GitHubPullRequestCodeRevision) async throws -> [GitHubPullRequestCodeThread] {
        let pages: CodePages<GitHubPullRequestCodeThread> = try await readCodePages(
            snapshot, field: "reviewThreads", pageSize: 30,
            selection: """
                id path line diffSide isOutdated isResolved
                comments(first: 20) { nodes { id body author { login } url } pageInfo { hasNextPage endCursor } }
                """
        )
        return pages.nodes
    }

    func setPullRequestCodeFileViewed(
        _ file: GitHubPullRequestFile, viewed: Bool, in snapshot: GitHubPullRequestCodeRevision,
        using state: GitHubPullRequestViewedFiles
    ) async throws {
        guard state.revision == snapshot else { throw GitHubPullRequestFilesError.revisionChanged }
        guard state.files[file.path] != nil else { throw ReadError.invalidResponse(.pullRequests) }
        try await validatePullRequestCodeRevision(snapshot)
        let mutation = viewed ? "markFileAsViewed" : "unmarkFileAsViewed"
        let query = """
            mutation($id: ID!, $path: String!) {
              \(mutation)(input: {pullRequestId: $id, path: $path}) { clientMutationId }
            }
            """
        let _: CodeViewedMutation = try await pullRequestRemoteCodeReader().read(
            ["api", "graphql", "--hostname", "github.com", "-f", "query=\(query)",
             "-f", "id=\(state.pullRequestID)", "-f", "path=\(file.path)", "--jq", ".data.\(mutation)"],
            for: .pullRequests
        )
        try await validatePullRequestCodeRevision(snapshot)
    }

    private static func isCodeCommit(_ oid: String) -> Bool {
        oid.wholeMatch(of: #/[0-9a-f]{40}/#) != nil
    }

    private static func isCodePath(_ path: String) -> Bool {
        !path.isEmpty && !path.utf8.contains(0) && path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private func codeEndpoint(_ snapshot: GitHubPullRequestCodeRevision, commit: GitHubPullRequestCodeCommit?) throws -> String {
        guard let commit else { return snapshot.endpoint }
        guard commit.revision == snapshot else { throw GitHubPullRequestFilesError.revisionChanged }
        return "repos/\(snapshot.reference.repository.slug)/commits/\(commit.id)"
    }

    private func readCodePages<Node: Decodable & Sendable>(
        _ snapshot: GitHubPullRequestCodeRevision, field: String, pageSize: Int = 100, selection: String
    ) async throws -> CodePages<Node> {
        let query = """
            query($owner: String!, $name: String!, $number: Int!, $after: String) {
              repository(owner: $owner, name: $name) {
                pullRequest(number: $number) {
                  id url headRefOid baseRefOid
                  entries: \(field)(first: \(pageSize), after: $after) {
                    nodes { \(selection) }
                    pageInfo { hasNextPage endCursor }
                  }
                }
              }
            }
            """
        let reference = snapshot.reference
        let repository = reference.repository.slug.split(separator: "/", maxSplits: 1)
        let arguments = [
            "api", "graphql", "--hostname", "github.com", "-f", "query=\(query)",
            "-f", "owner=\(repository[0])", "-f", "name=\(repository[1])", "-F", "number=\(reference.number)",
            "--jq", ".data.repository.pullRequest"
        ]
        let remote = pullRequestRemoteCodeReader()
        var nodes: [Node] = []
        var id = ""
        var cursor: String?
        var cursors = Set<String>()
        for _ in 0..<30 {
            let page: CodeGraphQLPage<Node> = try await remote.read(
                arguments + (cursor.map { ["-f", "after=\($0)"] } ?? []), for: .pullRequests,
                outputLimit: 8 * 1024 * 1024
            )
            guard GitHubPullRequestReference(url: page.url) == reference, !page.id.isEmpty,
                  id.isEmpty || page.id == id else { throw ReadError.invalidResponse(.pullRequests) }
            guard page.headRefOid == snapshot.head, page.baseRefOid == snapshot.base else {
                throw GitHubPullRequestFilesError.revisionChanged
            }
            id = page.id
            guard let entries = page.entries, let received = entries.nodes else {
                if field == "files" { return CodePages(id: id, nodes: nodes, partial: true) }
                throw ReadError.invalidResponse(.pullRequests)
            }
            nodes.append(contentsOf: received.compactMap { $0 })
            let info = entries.pageInfo
            guard info.hasNextPage else { return CodePages(id: id, nodes: nodes, partial: false) }
            guard let next = info.endCursor, !next.isEmpty, cursors.insert(next).inserted else {
                throw ReadError.invalidResponse(.pullRequests)
            }
            cursor = next
        }
        return CodePages(id: id, nodes: nodes, partial: true)
    }
}

private struct CodeCommitParents: Decodable {
    let sha: String
    let parents: [String]
}

private struct CodeMergeBase: Decodable {
    let mergeBase: String?
}

private struct CodeContextFiles: Decodable {
    struct Blob: Decodable {
        let oid: String?
        let byteSize: Int?
        let isBinary: Bool?
        let isTruncated: Bool?
        let text: String?

        var verifiedText: String? {
            guard isBinary == false, isTruncated == false, let text, let byteSize,
                  byteSize <= 512 * 1024, text.utf8.count == byteSize, !text.utf8.contains(0) else { return nil }
            var hash = Insecure.SHA1()
            hash.update(data: Data("blob \(byteSize)\0".utf8))
            hash.update(data: Data(text.utf8))
            return hash.finalize().map { String(format: "%02x", $0) }.joined() == oid ? text : nil
        }
    }

    let nameWithOwner: String
    let old: Blob?
    let new: Blob?
}

private struct CodeGraphQLPage<Node: Decodable & Sendable>: Decodable {
    struct Entries: Decodable {
        let nodes: [Node?]?
        let pageInfo: GitHubCodeConnection<Node>.PageInfo
    }
    let id: String
    let url: String
    let headRefOid: String
    let baseRefOid: String
    let entries: Entries?
}

private struct CodePages<Node> {
    let id: String
    let nodes: [Node]
    let partial: Bool
}

private struct CodeCommitNode: Decodable, Sendable {
    struct Commit: Decodable, Sendable {
        let oid: String
        let messageHeadline: String
    }

    let commit: Commit
}

private struct CodeCommitFiles: Decodable {
    let sha: String
    let files: [GitHubPullRequestFile]
}

private struct CodeViewedFile: Decodable, Sendable {
    let path: String
    let viewerViewedState: GitHubPullRequestViewedFiles.State
}

private struct CodeViewedMutation: Decodable {
    private enum CodingKeys: CodingKey { case clientMutationId }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        guard fields.contains(.clientMutationId) else {
            throw GitHubReader.ReadError.invalidResponse(.pullRequests)
        }
    }
}

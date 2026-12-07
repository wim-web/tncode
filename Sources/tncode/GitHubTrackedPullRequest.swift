import Foundation

extension GitHubReader {
    /// T3 Code's branchPullRequest: the checkout branch's open pull request, else the one updated last, so a merged
    /// or closed pull request still belongs to its branch. A branch pushed without an upstream is looked up by its own
    /// name on the checkout's remote. The default branch has none.
    func trackedPullRequest(exactCheckout: Bool) async throws -> GitHubPullRequestDetails? {
        let git = GitWorkspace(path: directory)
        if exactCheckout {
            let root = try await git.repositoryRoot()
            guard URL(fileURLWithPath: root).resolvingSymlinksInPath().path ==
                    URL(fileURLWithPath: directory).resolvingSymlinksInPath().path else { return nil }
        }
        guard let tracked = try await trackedBranch(git) else { return nil }

        struct Repository: Decodable {
            struct Parent: Decodable { let full_name: String }
            let full_name: String
            let fork: Bool
            let parent: Parent?
            let default_branch: String?
        }
        let source = GitHubAgentPullRequests(reader: self, repository: tracked.repository)
        let metadata = try JSONDecoder().decode(Repository.self, from: await source.api(path: "repos/\(tracked.repository.slug)"))
        guard GitHubRepository(nameWithOwner: metadata.full_name) == tracked.repository else { return nil }
        if !metadata.fork, metadata.default_branch.map({ $0.utf8.elementsEqual(tracked.branch.utf8) }) == true {
            return nil
        }
        var matches = try await source.branchPullRequests(tracked.branch, from: tracked.repository)
        if metadata.fork {
            guard let parent = metadata.parent.flatMap({ GitHubRepository(nameWithOwner: $0.full_name) }) else { return nil }
            let upstream = GitHubAgentPullRequests(reader: self, repository: parent)
            matches += try await upstream.branchPullRequests(tracked.branch, from: tracked.repository)
        }
        let open = matches.filter(\.isOpen)
        let reference: GitHubPullRequestReference
        if open.isEmpty {
            guard let latest = matches.max(by: { $0.updatedAt < $1.updatedAt }) else { return nil }
            reference = latest.reference
        } else {
            guard open.count == 1 else { return nil }
            reference = open[0].reference
        }
        let details = try await linkedPullRequestDetails(for: reference, includeMergeability: true)
        guard details.headRef.utf8.elementsEqual(tracked.branch.utf8),
              details.headRepository == nil || details.headRepository == tracked.repository,
              try await trackedBranch(git) == tracked else { return nil }
        return details
    }

    private struct TrackedBranch: Equatable {
        let localRef: Data
        let remote: String
        let branch: String
        let trackingHead: Data
        let repository: GitHubRepository
    }

    private func trackedBranch(_ git: GitWorkspace) async throws -> TrackedBranch? {
        guard let local = try await git.currentBranch() else { return nil }
        let localRef = "refs/heads/" + local
        let result = try await git.run([
            "for-each-ref", "--format=%(refname)%00%(upstream)%00%(upstream:remotename)%00%(upstream:remoteref)",
            "--", localRef,
        ], outputLimit: 32 * 1024, cancellable: true)
        let prefix = "refs/heads/"
        guard !result.output.truncated,
              let row = String(data: result.output.bytes, encoding: .utf8)?.split(separator: "\n")
                .map({ $0.split(separator: "\0", omittingEmptySubsequences: false) })
                .first(where: { $0.count == 4 && $0[0].utf8.elementsEqual(localRef.utf8) }) else { return nil }
        if row[1].isEmpty {
            // Pushed without -u: the branch under its own name on origin, or on the only remote.
            let remotes = try await git.fetchRemotes()
            guard let remote = remotes.first(where: { $0.name == "origin" }) ?? (remotes.count == 1 ? remotes.first : nil),
                  let path = GitHubRepository.remotePath(remote.url, hosts: ["github.com"]),
                  let repository = GitHubRepository(remotePath: path) else { return nil }
            return TrackedBranch(localRef: Data(localRef.utf8), remote: remote.name, branch: local,
                                 trackingHead: Data(), repository: repository)
        }
        guard !row[2].isEmpty, row[2] != ".", row[3].hasPrefix(prefix) else { return nil }
        let remote = String(row[2])
        let branch = String(row[3].dropFirst(prefix.count))
        let head = try await git.run(["rev-parse", "--verify", "--quiet", "--end-of-options", String(row[1])],
                                     outputLimit: 128, acceptedStatuses: [0, 1], cancellable: true)
        guard head.status == 0, !head.output.truncated else { return nil }
        let fetchURL = try await git.run(["remote", "get-url", "--", remote], outputLimit: 64 * 1024, cancellable: true)
        guard !fetchURL.output.truncated, fetchURL.output.bytes.last == 10,
              let url = String(data: fetchURL.output.bytes.dropLast(), encoding: .utf8),
              let path = GitHubRepository.remotePath(url, hosts: ["github.com"]),
              let repository = GitHubRepository(remotePath: path) else { return nil }
        return TrackedBranch(localRef: Data(localRef.utf8), remote: remote, branch: branch,
                             trackingHead: head.output.bytes, repository: repository)
    }
}

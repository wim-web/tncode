import Foundation

// The Git commands behind Thread details' Git actions, as T3 Code's GitVcsDriver runs them: the status the
// quick action reads, push (with an upstream when the branch has none), `pull --ff-only`, the feature branch
// for "Commit on new branch", `git init`, and the range a pull request description is written from.
// Committing goes through `GitWorkspace.commit`, the same path as the Diff panel.

struct GitPushResult: Equatable, Sendable {
    let branch: String
    /// `remote/branch` the push went to.
    let upstream: String
}

struct GitPullResult: Equatable, Sendable {
    let refName: String
    let upstream: String?
    let pulled: Bool
}

/// A repository just created on GitHub for "Publish repository".
struct GitHubPublishedRepository: Equatable, Sendable {
    let nameWithOwner: String
    let url: URL
    let cloneURL: String
    let sshURL: String
}

enum GitPublishProtocol: String, CaseIterable, Sendable {
    case ssh, https
}

struct GitPublishResult: Equatable, Sendable {
    let repository: GitHubPublishedRepository
    let remoteName: String
    let branch: String
    /// False when the folder has no commit yet: the remote is set up and nothing was pushed.
    let pushed: Bool
}

extension GitHubReader {
    /// The signed-in GitHub account, which the Repository field starts with.
    func viewerLogin() async throws -> String {
        struct User: Decodable { let login: String }
        let output = try await capture(["api", "user", "--hostname", "github.com", "--method", "GET"], for: .pullRequests)
        return try JSONDecoder().decode(User.self, from: output.bytes).login
    }

    /// T3 Code's GitHub `createRepository`: an empty repository under the account, or under one of its organizations.
    func createRepository(owner: String, name: String, isPrivate: Bool, viewer: String) async throws -> GitHubPublishedRepository {
        struct Response: Decodable {
            let full_name: String
            let html_url: URL
            let clone_url: String
            let ssh_url: String
        }
        let path = owner.caseInsensitiveCompare(viewer) == .orderedSame ? "user/repos" : "orgs/\(owner)/repos"
        let output = try await capture(["api", path, "--hostname", "github.com", "--method", "POST",
                                        "-f", "name=\(name)", "-F", "private=\(isPrivate)"],
                                       for: .pullRequests, reportCommandFailure: true)
        let response = try JSONDecoder().decode(Response.self, from: output.bytes)
        return GitHubPublishedRepository(nameWithOwner: response.full_name, url: response.html_url,
                                         cloneURL: response.clone_url, sshURL: response.ssh_url)
    }
}

/// `readRangeContext`: the commits, the diffstat and the patch since the base, for a pull request description.
struct GitRangeContext: Equatable, Sendable {
    let commitSummary: String
    let diffSummary: String
    let diffPatch: String
}

/// The app's error, which `GitWorkspace`'s own `WorkspaceError` hides inside the extension.
private typealias GitActionsError = WorkspaceError

extension GitWorkspace {
    /// T3 Code's VCS status for the Git actions. A folder outside any repository reads as `notRepository`.
    /// The open pull request is not Git's to know; the caller fills `hasOpenPullRequest` in.
    func actionsStatus() async throws -> GitActionsStatus {
        guard try await isInsideWorkTree() else { return .notRepository }
        let root = try await repositoryRoot()
        let header = try await run(["status", "--porcelain=2", "--branch", "-z", "--untracked-files=no"], in: root)
        var refName: String?
        var upstream: String?
        var tracked = false
        var unborn = false
        var ahead = 0
        var behind = 0
        for record in header.output.bytes.split(separator: 0) {
            let line = String(decoding: record, as: UTF8.self)
            if line == "# branch.oid (initial)" {
                unborn = true
            } else if line.hasPrefix("# branch.head ") {
                let value = String(line.dropFirst(14)).trimmingCharacters(in: .whitespaces)
                refName = value == "(detached)" || value == "(unknown)" ? nil : value
            } else if line.hasPrefix("# branch.upstream ") {
                let value = String(line.dropFirst(18)).trimmingCharacters(in: .whitespaces)
                upstream = value.isEmpty ? nil : value
            } else if line.hasPrefix("# branch.ab ") {
                tracked = true
                for field in line.dropFirst(12).split(separator: " ") {
                    if field.hasPrefix("+") { ahead = Int(field.dropFirst()) ?? 0 }
                    if field.hasPrefix("-") { behind = Int(field.dropFirst()) ?? 0 }
                }
            }
        }
        // An upstream whose remote branch is gone has no ahead/behind line; it no longer counts.
        let hasUpstream = upstream != nil && (tracked || unborn)
        if !hasUpstream { ahead = 0; behind = 0 }

        let workingChanges = try await changes(in: root)
        let head = try await headObjectID()
        let lines = try await workingTreeLineCounts(head: head, root: root)
        let files = workingChanges.map { change -> GitActionsStatus.File in
            let counts = lines[change.path] ?? (0, 0)
            return GitActionsStatus.File(path: change.path, insertions: counts.0, deletions: counts.1)
        }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }

        let remotes = try await remoteNames(in: root)
        let refs = try await branchRefs()
        let knowsDefault = refs.contains(where: \.isDefault)
        var isDefault = false
        if let refName {
            isDefault = refs.contains { ref in !ref.isRemote && ref.isDefault && ref.name == refName }
                || (!knowsDefault && (refName == "main" || refName == "master"))
        }
        var aheadOfDefault = 0
        if let refName, head != nil {
            let base = try? await automaticComparisonRef(branch: refName, refs: refs, remotes: remotes, root: root)
            func aheadOfBase() async -> Int {
                guard let base else { return 0 }
                guard let result = try? await run(["rev-list", "--count", "--end-of-options", base + "..HEAD"], in: root,
                                                  acceptedStatuses: [0, 128]),
                      result.status == 0 else { return 0 }
                return Int(String(decoding: result.output.bytes, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            }
            // A branch without an upstream counts its commits past the base, as T3 Code does.
            if !hasUpstream { ahead = await aheadOfBase() }
            if !isDefault { aheadOfDefault = hasUpstream ? await aheadOfBase() : ahead }
        }

        return GitActionsStatus(
            isRepo: true, rootPath: root, refName: refName, isDefaultRef: isDefault,
            hasWorkingTreeChanges: !workingChanges.isEmpty, files: files,
            insertions: files.reduce(0) { $0 + $1.insertions }, deletions: files.reduce(0) { $0 + $1.deletions },
            hasUpstream: hasUpstream, hasPrimaryRemote: !remotes.isEmpty,
            aheadCount: ahead, behindCount: behind, aheadOfDefaultCount: aheadOfDefault
        )
    }

    /// `git diff-index -M --numstat HEAD`: added and removed lines of each tracked change. Binary files and
    /// untracked files count as zero, as in T3 Code.
    private func workingTreeLineCounts(head: String?, root: String) async throws -> [String: (Int, Int)] {
        let base: String
        if let head {
            base = head
        } else {
            let empty = try await run(["hash-object", "-t", "tree", "/dev/null"], in: root)
            base = String(decoding: empty.output.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let result = try await run(["-c", "diff.relative=false", "diff-index", "-M", "--numstat", "-z", base, "--"],
                                   in: root, outputLimit: 4 * 1024 * 1024)
        var counts: [String: (Int, Int)] = [:]
        var fields = result.output.bytes.split(separator: 0, omittingEmptySubsequences: false).makeIterator()
        while let field = fields.next(), !field.isEmpty {
            let columns = field.split(separator: 9, maxSplits: 2, omittingEmptySubsequences: false)
            guard columns.count == 3 else { break }
            let insertions = Int(String(decoding: columns[0], as: UTF8.self)) ?? 0
            let deletions = Int(String(decoding: columns[1], as: UTF8.self)) ?? 0
            var path = Data(columns[2])
            if path.isEmpty {
                // A rename names its old path, then its new one.
                guard fields.next() != nil, let renamed = fields.next() else { break }
                path = Data(renamed)
            }
            let name = String(decoding: path, as: UTF8.self)
            let previous = counts[name] ?? (0, 0)
            counts[name] = (previous.0 + insertions, previous.1 + deletions)
        }
        return counts
    }

    /// `pushCurrentBranch`: to the branch's upstream when it has one, otherwise to `remote` (by default `origin`,
    /// or the first remote) with `--set-upstream`, so the next push and pull know where to go. A branch whose
    /// upstream is another branch, the one it was cut from, is published under its own name instead, with that
    /// branch recorded as its base, as T3 Code does.
    func pushCurrentBranch(remote requested: String? = nil,
                           onOutput: (@Sendable (String) -> Void)? = nil) async throws -> GitPushResult {
        guard let branch = try await currentBranch() else { throw GitActionsError("Cannot push from detached HEAD.") }
        let root = try await repositoryRoot()
        let ref = "refs/heads/" + branch
        let row = try await run(["for-each-ref", "--format=%(upstream:remotename)%00%(upstream:remoteref)", "--", ref],
                                in: root, outputLimit: 32 * 1024)
        let fields = String(decoding: row.output.bytes, as: UTF8.self)
            .trimmingCharacters(in: .newlines)
            .split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        if requested == nil, fields.count == 2, !fields[0].isEmpty, fields[1].hasPrefix("refs/heads/") {
            let remote = fields[0]
            let upstreamBranch = String(fields[1].dropFirst("refs/heads/".count))
            if remote != ".", Self.isAlias(of: upstreamBranch, branch: branch, upstream: remote + "/" + upstreamBranch) {
                _ = try await run(["push", "--", remote, "HEAD:" + fields[1]], in: root, onOutput: onOutput)
                try? await shareBranchBase(branch)
                return GitPushResult(branch: branch, upstream: remote + "/" + upstreamBranch)
            }
            return try await publishTrackingBranch(branch, base: upstreamBranch, baseRemote: remote, root: root,
                                                   onOutput: onOutput)
        }
        let remotes = try await remoteNames(in: root)
        guard let remote = requested.flatMap({ remotes.contains($0) ? $0 : nil })
                ?? (remotes.contains("origin") ? "origin" : remotes.first) else {
            throw GitActionsError("Cannot push because no git remote is configured for this repository.")
        }
        _ = try await run(["push", "--set-upstream", "--", remote, ref + ":" + ref], in: root, onOutput: onOutput)
        try? await shareBranchBase(branch)
        return GitPushResult(branch: branch, upstream: remote + "/" + branch)
    }

    /// `isAliasOfUpstreamHead`: the upstream is the branch itself on its remote, not another branch it tracks.
    static func isAlias(of upstreamBranch: String, branch: String, upstream: String) -> Bool {
        branch == upstreamBranch || (branch.hasSuffix("/" + upstreamBranch) && upstream.hasSuffix("/" + branch))
    }

    /// T3 Code's push of a branch that tracks the branch it was cut from (`git switch -c topic --track origin/main`,
    /// or a local upstream): the upstream becomes the recorded base when none is recorded yet, the branch goes to
    /// its push remote under its own name, and that becomes its upstream.
    private func publishTrackingBranch(_ branch: String, base: String, baseRemote: String, root: String,
                                       onOutput: (@Sendable (String) -> Void)?) async throws -> GitPushResult {
        var pushRemote = try await configValue("branch.\(branch).pushRemote")
        if pushRemote == nil { pushRemote = try await configValue("remote.pushDefault") }
        if pushRemote == nil { pushRemote = Self.primaryRemote(in: try await remoteNames(in: root)) }
        guard let remote = pushRemote ?? (baseRemote == "." ? nil : baseRemote) else {
            throw GitActionsError("Cannot push because no git remote is configured for this repository.")
        }
        // `resolvePublishBranchName`: a local `origin/topic` goes to origin as `topic`.
        let publishBranch = baseRemote != "." && branch.hasPrefix(remote + "/") && branch.count > remote.count + 1
            ? String(branch.dropFirst(remote.count + 1)) : branch
        if try await readBranchBase(branch) == nil {
            try await writeConfigValue(Self.branchBaseKey(branch), base)
            if try await configValue(Self.branchBaseRefKey(branch)) == nil {
                try await writeConfigValue(Self.branchBaseRefKey(branch),
                                           baseRemote == "." ? "refs/heads/" + base : "refs/remotes/\(baseRemote)/\(base)")
            }
        }
        _ = try await run(["push", "--", remote, "HEAD:refs/heads/" + publishBranch], in: root, onOutput: onOutput)
        // `recordPushedUpstream`.
        try await writeConfigValue("branch.\(branch).merge", "refs/heads/" + publishBranch)
        try await writeConfigValue("branch.\(branch).remote", remote)
        if let rebase = try await configValue("branch.autoSetupRebase"), rebase == "always" || rebase == "remote" {
            try await writeConfigValue("branch.\(branch).rebase", "true")
        }
        try? await shareBranchBase(branch)
        return GitPushResult(branch: branch, upstream: remote + "/" + publishBranch)
    }

    /// `pullCurrentBranch`: `git pull --ff-only` from the upstream.
    func pullFastForward() async throws -> GitPullResult {
        guard let branch = try await currentBranch() else { throw GitActionsError("Cannot pull from detached HEAD.") }
        let root = try await repositoryRoot()
        let upstreamName = try await run(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"], in: root,
                                         acceptedStatuses: [0, 128])
        let upstream = String(decoding: upstreamName.output.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard upstreamName.status == 0, !upstream.isEmpty else {
            throw GitActionsError("Current branch has no upstream configured. Push with upstream first.")
        }
        let before = try await headObjectID()
        _ = try await run(["pull", "--ff-only"], in: root)
        let after = try await headObjectID()
        return GitPullResult(refName: branch, upstream: upstream, pulled: before == nil || before != after)
    }

    /// `listLocalBranchNames`.
    func localBranchNames() async throws -> [String] {
        let result = try await run(["for-each-ref", "--format=%(refname:lstrip=2)", "refs/heads/"])
        return String(decoding: result.output.bytes, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// `runFeatureBranchStep`: a new branch at HEAD named after `preferred`, made unique, then checked out with the
    /// working tree as it is.
    func checkOutFeatureBranch(named preferred: String) async throws -> String {
        let name = GitFeatureBranch.resolve(existing: try await localBranchNames(), preferred: preferred)
        try await createBranch(name, from: "HEAD", protecting: [], beforeSwitch: { _ in })
        return name
    }

    /// `publishRepository`'s Git half: the new repository as `remoteName`, then the branch pushed to it with an
    /// upstream when there is a commit to push.
    func publish(to repository: GitHubPublishedRepository, remoteName: String, using transport: GitPublishProtocol)
        async throws -> GitPublishResult {
        guard !remoteName.isEmpty, !remoteName.hasPrefix("-") else { throw GitActionsError("Enter a remote name.") }
        let root = try await repositoryRoot()
        _ = try await run(["remote", "add", remoteName, transport == .ssh ? repository.sshURL : repository.cloneURL],
                          in: root)
        guard try await headObjectID() != nil else {
            return GitPublishResult(repository: repository, remoteName: remoteName,
                                    branch: try await currentBranch() ?? "main", pushed: false)
        }
        let pushed = try await pushCurrentBranch(remote: remoteName)
        return GitPublishResult(repository: repository, remoteName: remoteName, branch: pushed.branch, pushed: true)
    }

    /// `initRepo`.
    func initRepository() async throws {
        _ = try await run(["init"])
    }

    /// `readRangeContext` against `base`: `log --oneline base..HEAD`, `diff --stat base...HEAD` and the patch,
    /// each cut at T3 Code's sizes.
    func rangeContext(base: String) async throws -> GitRangeContext {
        let root = try await repositoryRoot()
        func read(_ arguments: [String], limit: Int) async throws -> String {
            let result = try await run(arguments, in: root, outputLimit: limit)
            let text = String(decoding: result.output.bytes, as: UTF8.self)
            return result.output.truncated ? text + "\n\n[truncated]" : text
        }
        return GitRangeContext(
            commitSummary: try await read(["log", "--oneline", "--no-color", "--no-decorate", "--no-show-signature",
                                           "--end-of-options", base + "..HEAD"], limit: 20_000),
            diffSummary: try await read(["-c", "diff.relative=false", "diff", "--stat", "--no-color",
                                         "--end-of-options", base + "...HEAD"], limit: 20_000),
            diffPatch: try await read(["-c", "diff.relative=false", "diff", "--no-color", "--no-ext-diff", "--no-textconv",
                                       "--patch", "--minimal", "--end-of-options", base + "...HEAD"], limit: 60_000)
        )
    }

    /// The ref a pull request into `base` is compared with: the remote's copy when there is one.
    func pullRequestBaseRef(_ base: String) async throws -> String? {
        let root = try await repositoryRoot()
        let remotes = try await remoteNames(in: root)
        let candidates = (remotes.contains("origin") ? ["origin"] : []) + remotes.filter { $0 != "origin" }
        for ref in candidates.map({ "refs/remotes/\($0)/\(base)" }) + ["refs/heads/" + base] {
            let result = try await run(["rev-parse", "--verify", "--quiet", "--end-of-options", ref + "^{commit}"],
                                       in: root, acceptedStatuses: [0, 1])
            if result.status == 0 { return ref }
        }
        return nil
    }
}

import Foundation

// T3 Code's record of the branch a branch was cut from, and the base its pull requests target.
//
// When T3 Code creates a thread's worktree branch it writes `branch.<name>.t3-merge-base` (the base, named as on the
// host) and, when the base came from a remote, `branch.<name>.t3-merge-base-ref` (that remote-tracking ref). On a
// GitHub repository it also writes `branch.<name>.gh-merge-base`, the key the GitHub CLI reads, which is where T3 Code
// kept the record before it had its own. `resolvePrBase` reads them back, so a thread worktree made from
// `release/1.2` opens its pull request against `release/1.2`.

/// `resolveBranchBase`: the ref a base resolves to, and the branch it names on the host.
struct GitBranchBase: Equatable, Sendable {
    let ref: String
    let branch: String
}

/// `resolvePrBase`'s answer: the branch the host gets as the base, and the ref the description's range is read
/// against.
struct GitPullRequestBase: Equatable, Sendable {
    let branch: String
    let ref: String
}

extension GitWorkspace {
    static func branchBaseKey(_ branch: String) -> String { "branch.\(branch).t3-merge-base" }
    static func branchBaseRefKey(_ branch: String) -> String { "branch.\(branch).t3-merge-base-ref" }
    /// The GitHub CLI's key, which T3 Code wrote before it had a key of its own and still shares with `gh`.
    static func legacyBranchBaseKey(_ branch: String) -> String { "branch.\(branch).gh-merge-base" }

    /// `readConfigValue`: the value, trimmed; nil when it is unset or blank.
    func configValue(_ key: String) async throws -> String? {
        let result = try await run(["config", "--get", key], outputLimit: 64 * 1024, acceptedStatuses: [0, 1])
        guard result.status == 0, !result.output.truncated else { return nil }
        let value = String(decoding: result.output.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// `writeConfigValue`.
    func writeConfigValue(_ key: String, _ value: String) async throws {
        _ = try await run(["config", "--", key, value])
    }

    /// `readBranchBase`: T3 Code's record of the base, else the GitHub CLI's.
    func readBranchBase(_ branch: String) async throws -> String? {
        if let base = try await configValue(Self.branchBaseKey(branch)) { return base }
        return try await configValue(Self.legacyBranchBaseKey(branch))
    }

    /// The remotes in Git's order.
    func remoteNamesInOrder() async throws -> [String] {
        let result = try await run(["remote"], outputLimit: 64 * 1024)
        return String(decoding: result.output.bytes, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    /// `resolvePrimaryRemoteName`: origin, else the first remote.
    static func primaryRemote(in remotes: [String]) -> String? {
        remotes.contains("origin") ? "origin" : remotes.first
    }

    /// The commit a ref points at, or nil when there is no such ref.
    func commit(of ref: String) async throws -> String? {
        let result = try await run(["rev-parse", "--verify", "--quiet", "--end-of-options", ref + "^{commit}"],
                                   outputLimit: 1024, acceptedStatuses: [0, 1])
        guard result.status == 0 else { return nil }
        let sha = String(decoding: result.output.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    /// `resolveBranchBase`: a branch name, a local or remote-tracking ref, or a name only the primary remote has.
    /// A commit or anything else that names no branch resolves to nil.
    func resolveBranchBase(_ refName: String) async throws -> GitBranchBase? {
        let result = try await run(["rev-parse", "--symbolic-full-name", "--verify", "--end-of-options", refName],
                                   outputLimit: 64 * 1024, acceptedStatuses: [0, 128])
        let remotes = try await remoteNamesInOrder()
        guard result.status == 0 else {
            guard let remote = Self.primaryRemote(in: remotes) else { return nil }
            let remoteRef = "refs/remotes/\(remote)/\(refName)"
            let exists = try await run(["show-ref", "--verify", "--quiet", remoteRef], acceptedStatuses: [0, 1])
            return exists.status == 0 ? GitBranchBase(ref: remoteRef, branch: refName) : nil
        }
        let ref = String(decoding: result.output.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if ref.hasPrefix("refs/heads/") { return GitBranchBase(ref: ref, branch: String(ref.dropFirst(11))) }
        guard ref.hasPrefix("refs/remotes/") else { return nil }
        let remoteRef = ref.dropFirst(13)
        // The longest remote name first, so `origin/fork` wins over `origin` for `origin/fork/main`.
        for remote in remotes.sorted(by: { $0.count > $1.count }) where remoteRef.hasPrefix(remote + "/") {
            let branch = remoteRef.dropFirst(remote.count + 1)
            return branch.isEmpty ? nil : GitBranchBase(ref: ref, branch: String(branch))
        }
        return nil
    }

    /// T3 Code's `createWorktree` for a thread: the worktree on its new branch, then the record of the base the
    /// branch was cut from. A base Git refuses to record is left out, as T3 Code leaves it out; pull requests then
    /// fall back to the default branch.
    func createWorktreeRecordingBase(_ checkout: PendingCheckout, legacy: Bool = false) async throws -> String {
        let path = try await createWorktree(checkout, legacy: legacy)
        if let base = checkout.base { try? await recordBranchBase(checkout.branch, from: base) }
        return path
    }

    /// `createWorktree`'s record of the base a new branch was cut from, then `shareBranchBase`. Nothing is recorded
    /// for a base that names no branch, such as a commit.
    func recordBranchBase(_ branch: String, from baseRefName: String) async throws {
        guard let base = try await resolveBranchBase(baseRefName) else { return }
        try await writeConfigValue(Self.branchBaseKey(branch), base.branch)
        if base.ref.hasPrefix("refs/remotes/") {
            try await writeConfigValue(Self.branchBaseRefKey(branch), base.ref)
        }
        try await shareBranchBase(branch)
    }

    /// `shareBranchBase`: on a GitHub repository, the base goes where the GitHub CLI reads it too.
    func shareBranchBase(_ branch: String) async throws {
        guard let base = try await readBranchBase(branch) else { return }
        let remotes = try await fetchRemotes()
        guard let primary = Self.primaryRemote(in: remotes.map(\.name)),
              let url = remotes.first(where: { $0.name == primary })?.url,
              GitHubRepository.remotePath(url, hosts: ["github.com"]) != nil else { return }
        try await writeConfigValue(Self.legacyBranchBaseKey(branch), base)
    }

    /// `readCurrentUpstreamRef` for `branch`: its upstream without the `refs/remotes/` or `refs/heads/` prefix.
    func upstreamRef(of branch: String) async throws -> String? {
        let result = try await run(["rev-parse", "--symbolic-full-name", "\(branch)@{upstream}"],
                                   outputLimit: 64 * 1024, acceptedStatuses: [0, 128])
        guard result.status == 0 else { return nil }
        var ref = String(decoding: result.output.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["refs/remotes/", "refs/heads/"] where ref.hasPrefix(prefix) {
            ref = String(ref.dropFirst(prefix.count))
            break
        }
        return ref.isEmpty ? nil : ref
    }

    /// `extractBranchNameFromRemoteRef`: the branch an upstream such as `origin/release/1.2` names on its remote.
    static func branchName(inUpstream upstream: String, remote: String?) -> String {
        let ref = upstream.trimmingCharacters(in: .whitespacesAndNewlines)
        if ref.hasPrefix("refs/remotes/") { return branchName(inUpstream: String(ref.dropFirst(13)), remote: remote) }
        if let remote, ref.hasPrefix(remote + "/") {
            let branch = ref.dropFirst(remote.count + 1)
            return branch.isEmpty ? "" : String(branch)
        }
        guard let slash = ref.firstIndex(of: "/") else { return ref }
        return String(ref[ref.index(after: slash)...])
    }

    /// `resolveDefaultBranchName`: the branch `refs/remotes/<remote>/HEAD` points at.
    func remoteDefaultBranch(_ remote: String) async throws -> String? {
        let result = try await run(["rev-parse", "--verify", "--quiet", "--symbolic-full-name",
                                    "refs/remotes/\(remote)/HEAD"], outputLimit: 64 * 1024, acceptedStatuses: [0, 1])
        guard result.status == 0 else { return nil }
        let ref = String(decoding: result.output.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "refs/remotes/\(remote)/"
        guard ref.hasPrefix(prefix), ref.count > prefix.count else { return nil }
        return String(ref.dropFirst(prefix.count))
    }

    /// T3 Code's `resolvePrBase` for `branch`: the base recorded as a ref, the recorded base branch, the upstream
    /// when it is another branch of the same repository, the host's default branch, the primary remote's default
    /// branch, and last `main`.
    func pullRequestBase(branch: String, crossRepository: Bool = false,
                         hostDefaultBranch: () async -> String?) async throws -> GitPullRequestBase {
        if let configured = try await configValue(Self.branchBaseRefKey(branch)),
           configured.hasPrefix("refs/heads/") || configured.hasPrefix("refs/remotes/"),
           let base = try await resolveBranchBase(configured) {
            return GitPullRequestBase(branch: base.branch, ref: configured)
        }
        if let configured = try await readBranchBase(branch) {
            let isRef = configured.hasPrefix("refs/")
            let localRef = isRef ? configured : "refs/heads/" + configured
            if let local = try await resolveBranchBase(localRef) {
                // A local `origin/x` that a remote-tracking `origin/x` shadows is named by its full ref.
                var shadowsRemote = false
                if !isRef && configured.contains("/") {
                    shadowsRemote = try await resolveBranchBase("refs/remotes/" + configured) != nil
                }
                return GitPullRequestBase(branch: local.branch, ref: isRef || shadowsRemote ? localRef : local.branch)
            }
            if !isRef && configured.contains("/") {
                let remoteRef = "refs/remotes/" + configured
                if let remote = try await resolveBranchBase(remoteRef) {
                    return GitPullRequestBase(branch: remote.branch, ref: remoteRef)
                }
            }
            if let base = try await resolveBranchBase(configured) {
                return GitPullRequestBase(branch: base.branch, ref: base.branch)
            }
        }
        if !crossRepository, let upstream = try await upstreamRef(of: branch) {
            let remote = try await configValue("branch.\(branch).remote")
            // A local upstream is a branch name as it stands; T3 Code would cut `release/1.2` to `1.2` here.
            let name = remote == "." ? upstream : Self.branchName(inUpstream: upstream, remote: remote)
            if !name.isEmpty, name != branch { return GitPullRequestBase(branch: name, ref: name) }
        }
        if let name = await hostDefaultBranch(), !name.isEmpty {
            return GitPullRequestBase(branch: name, ref: name)
        }
        if let remote = Self.primaryRemote(in: try await remoteNamesInOrder()),
           let name = try await remoteDefaultBranch(remote) {
            return GitPullRequestBase(branch: name, ref: name)
        }
        return GitPullRequestBase(branch: "main", ref: "main")
    }
}

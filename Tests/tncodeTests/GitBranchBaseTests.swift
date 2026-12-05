import Foundation
import XCTest
@testable import tncode

/// T3 Code's record of the branch a branch was cut from, and the base pull requests target (`resolvePrBase`),
/// against throwaway repositories and a stand-in `gh`. No windows.
@MainActor
final class GitBranchBaseTests: XCTestCase {
    func testThreadWorktreeRecordsItsBaseAndItsPullRequestTargetsIt() async throws {
        let fixture = try BranchBaseFixture()
        defer { fixture.remove() }
        let git = GitWorkspace(path: fixture.clone.path)

        // From a local branch: the branch is the base.
        let local = try await fixture.worktree(git, branch: "thread/local", base: "refs/heads/release/1.2")
        var value = try await git.configValue("branch.thread/local.t3-merge-base")
        XCTAssertEqual(value, "release/1.2")
        value = try await git.configValue("branch.thread/local.t3-merge-base-ref")
        XCTAssertNil(value)
        value = try await git.configValue("branch.thread/local.gh-merge-base")
        XCTAssertNil(value, "Only a GitHub repository shares the base with gh.")
        var base = try await GitWorkspace(path: local).pullRequestBase(branch: "thread/local") { "main" }
        XCTAssertEqual(base, GitPullRequestBase(branch: "release/1.2", ref: "release/1.2"))

        // Started from the remote's copy: the remote-tracking ref is recorded too, and the range reads against it.
        let fetched = try await fixture.worktree(git, branch: "thread/fetched", base: "refs/heads/release/1.2",
                                                 fromRemote: true)
        value = try await git.configValue("branch.thread/fetched.t3-merge-base")
        XCTAssertEqual(value, "release/1.2")
        value = try await git.configValue("branch.thread/fetched.t3-merge-base-ref")
        XCTAssertEqual(value, "refs/remotes/origin/release/1.2")
        base = try await GitWorkspace(path: fetched).pullRequestBase(branch: "thread/fetched") { "main" }
        XCTAssertEqual(base, GitPullRequestBase(branch: "release/1.2", ref: "refs/remotes/origin/release/1.2"))

        // A remote branch picked as the base.
        _ = try await fixture.worktree(git, branch: "thread/remote", base: "refs/remotes/origin/release/1.2")
        base = try await git.pullRequestBase(branch: "thread/remote") { nil }
        XCTAssertEqual(base, GitPullRequestBase(branch: "release/1.2", ref: "refs/remotes/origin/release/1.2"))

        // A commit names no branch: nothing is recorded and the pull request targets the default branch.
        let head = try fixture.git(fixture.clone, "rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try await fixture.worktree(git, branch: "thread/commit", base: head)
        value = try await git.readBranchBase("thread/commit")
        XCTAssertNil(value)
        base = try await git.pullRequestBase(branch: "thread/commit") { "trunk" }
        XCTAssertEqual(base, GitPullRequestBase(branch: "trunk", ref: "trunk"), "The host's default branch comes first.")
        try fixture.git(fixture.clone, "remote", "set-head", "origin", "release/1.2")
        base = try await git.pullRequestBase(branch: "thread/commit") { nil }
        XCTAssertEqual(base, GitPullRequestBase(branch: "release/1.2", ref: "release/1.2"),
                       "Then the primary remote's default branch.")
        try fixture.git(fixture.clone, "remote", "remove", "origin")
        base = try await git.pullRequestBase(branch: "thread/commit") { nil }
        XCTAssertEqual(base, GitPullRequestBase(branch: "main", ref: "main"), "And last main.")
    }

    func testDiscardedWorktreeBranchTakesItsRecordedBaseAlong() async throws {
        let fixture = try BranchBaseFixture()
        defer { fixture.remove() }
        let git = GitWorkspace(path: fixture.clone.path)
        let target = fixture.root.appendingPathComponent("worktrees/discarded").path
        let checkout = try await git.pinWorktree(at: target, branch: "thread/discarded",
                                                 base: "refs/remotes/origin/release/1.2", owner: UUID())
        XCTAssertEqual(checkout.base, "refs/remotes/origin/release/1.2")
        _ = try await git.createWorktreeRecordingBase(checkout)
        var value = try await git.configValue("branch.thread/discarded.t3-merge-base-ref")
        XCTAssertEqual(value, "refs/remotes/origin/release/1.2")
        try await git.discardPendingCheckout(checkout, attached: true)
        value = try await git.configValue("branch.thread/discarded.t3-merge-base-ref")
        XCTAssertNil(value, "A later branch of the same name starts without it.")
        value = try await git.readBranchBase("thread/discarded")
        XCTAssertNil(value)

        // A checkout saved before bases were recorded decodes without one and records nothing.
        let saved = try JSONEncoder().encode(checkout)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        object.removeValue(forKey: "base")
        let old = try JSONDecoder().decode(GitWorkspace.PendingCheckout.self,
                                           from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.base)
    }

    func testPullRequestBaseReadsEachRecordInT3CodesOrder() async throws {
        let fixture = try BranchBaseFixture()
        defer { fixture.remove() }
        let git = GitWorkspace(path: fixture.clone.path)
        let host: () async -> String? = { "main" }

        // The recorded remote-tracking ref wins over the recorded branch.
        try fixture.git(fixture.clone, "branch", "topic")
        try fixture.git(fixture.clone, "config", "branch.topic.t3-merge-base", "main")
        try fixture.git(fixture.clone, "config", "branch.topic.t3-merge-base-ref", "refs/remotes/origin/release/1.2")
        var base = try await git.pullRequestBase(branch: "topic", hostDefaultBranch: host)
        XCTAssertEqual(base, GitPullRequestBase(branch: "release/1.2", ref: "refs/remotes/origin/release/1.2"))
        // A recorded ref that names no branch is passed over.
        try fixture.git(fixture.clone, "config", "branch.topic.t3-merge-base-ref", "refs/tags/v1")
        base = try await git.pullRequestBase(branch: "topic", hostDefaultBranch: host)
        XCTAssertEqual(base, GitPullRequestBase(branch: "main", ref: "main"))

        // The GitHub CLI's key stands in for T3 Code's.
        try fixture.git(fixture.clone, "branch", "legacy")
        try fixture.git(fixture.clone, "config", "branch.legacy.gh-merge-base", "release/1.2")
        base = try await git.pullRequestBase(branch: "legacy", hostDefaultBranch: host)
        XCTAssertEqual(base, GitPullRequestBase(branch: "release/1.2", ref: "release/1.2"))

        // A recorded `remote/branch` with no local branch of that name is the remote's branch.
        try fixture.git(fixture.clone, "push", "-q", "origin", "main:refs/heads/hotfix")
        try fixture.git(fixture.clone, "fetch", "-q", "origin")
        try fixture.git(fixture.clone, "branch", "remote-only")
        try fixture.git(fixture.clone, "config", "branch.remote-only.t3-merge-base", "origin/hotfix")
        base = try await git.pullRequestBase(branch: "remote-only", hostDefaultBranch: host)
        XCTAssertEqual(base, GitPullRequestBase(branch: "hotfix", ref: "refs/remotes/origin/hotfix"))

        // Without a record, a branch that tracks another branch targets it, unless that branch is in a fork.
        try fixture.git(fixture.clone, "branch", "--track", "tracking", "origin/release/1.2")
        base = try await git.pullRequestBase(branch: "tracking", hostDefaultBranch: host)
        XCTAssertEqual(base, GitPullRequestBase(branch: "release/1.2", ref: "release/1.2"))
        base = try await git.pullRequestBase(branch: "tracking", crossRepository: true, hostDefaultBranch: host)
        XCTAssertEqual(base, GitPullRequestBase(branch: "main", ref: "main"))
        try fixture.git(fixture.clone, "branch", "--track", "local-tracking", "release/1.2")
        base = try await git.pullRequestBase(branch: "local-tracking", hostDefaultBranch: host)
        XCTAssertEqual(base, GitPullRequestBase(branch: "release/1.2", ref: "release/1.2"))
        // Its own upstream is no base.
        base = try await git.pullRequestBase(branch: "release/1.2", hostDefaultBranch: host)
        XCTAssertEqual(base, GitPullRequestBase(branch: "main", ref: "main"))
    }

    func testPushPublishesABranchThatTracksItsBaseUnderItsOwnName() async throws {
        let fixture = try BranchBaseFixture()
        defer { fixture.remove() }
        let git = GitWorkspace(path: fixture.clone.path)
        let remoteMain = try fixture.git(fixture.remote, "rev-parse", "main")
        try fixture.git(fixture.clone, "switch", "-q", "-c", "feature", "--track", "origin/main")
        try fixture.write("feature\n", "feature.txt", in: fixture.clone)
        try fixture.git(fixture.clone, "add", "feature.txt")
        try fixture.git(fixture.clone, "commit", "-qm", "Feature")

        let pushed = try await git.pushCurrentBranch()
        XCTAssertEqual(pushed, GitPushResult(branch: "feature", upstream: "origin/feature"))
        XCTAssertEqual(try fixture.git(fixture.remote, "rev-parse", "main"), remoteMain, "The base is left alone.")
        XCTAssertEqual(try fixture.git(fixture.remote, "rev-parse", "feature"),
                       try fixture.git(fixture.clone, "rev-parse", "HEAD"))
        XCTAssertEqual(try fixture.git(fixture.clone, "rev-parse", "--abbrev-ref", "feature@{upstream}"), "origin/feature\n")
        var value = try await git.configValue("branch.feature.t3-merge-base")
        XCTAssertEqual(value, "main")
        value = try await git.configValue("branch.feature.t3-merge-base-ref")
        XCTAssertEqual(value, "refs/remotes/origin/main")
        let base = try await git.pullRequestBase(branch: "feature") { "trunk" }
        XCTAssertEqual(base, GitPullRequestBase(branch: "main", ref: "refs/remotes/origin/main"))

        // The next push goes to its own branch, which is now its upstream.
        try fixture.write("more\n", "feature.txt", in: fixture.clone)
        try fixture.git(fixture.clone, "commit", "-qam", "More")
        let again = try await git.pushCurrentBranch()
        XCTAssertEqual(again, GitPushResult(branch: "feature", upstream: "origin/feature"))
        XCTAssertEqual(try fixture.git(fixture.remote, "rev-parse", "main"), remoteMain)
    }

    func testGitHubRepositorySharesTheBaseAndPullRequestsTargetIt() async throws {
        let fixture = try BranchBaseFixture()
        defer { fixture.remove() }
        let git = GitWorkspace(path: fixture.clone.path)
        try fixture.git(fixture.clone, "remote", "set-url", "origin", "https://github.com/fixture/repo.git")
        let worktree = try await fixture.worktree(git, branch: "thread/pr", base: "refs/remotes/origin/release/1.2")
        let shared = try await git.configValue("branch.thread/pr.gh-merge-base")
        XCTAssertEqual(shared, "release/1.2", "gh reads the same base.")

        let repository = try XCTUnwrap(GitHubRepository(nameWithOwner: "fixture/repo"))
        let gh = try fixture.mockGitHubCLI(defaultBranch: "main")
        func service(_ directory: String) -> GitHubAgentPullRequests {
            GitHubAgentPullRequests(reader: GitHubReader(directory: directory, environment: [
                "PATH": gh.path + ":/usr/bin:/bin", "HOME": fixture.root.path,
            ]), repository: repository)
        }
        let target = try await service(worktree).createTarget(base: nil)
        XCTAssertEqual(target.branch, "thread/pr")
        XCTAssertEqual(target.base, "release/1.2")
        XCTAssertEqual(target.baseRef, "refs/remotes/origin/release/1.2")
        XCTAssertEqual(target.remote, "origin")
        // The agent's explicit base still wins.
        let explicit = try await service(worktree).createTarget(base: "main")
        XCTAssertEqual(explicit.base, "main")

        // On the base branch itself there is nothing to open a pull request from.
        do {
            _ = try await service(fixture.clone.path).createTarget(base: nil)
            XCTFail("Opened a pull request from main into main.")
        } catch {
            XCTAssertEqual(error.localizedDescription,
                           String(localized: "\("main") is the base branch. Check out a feature branch to create a PR."))
        }
    }

    func testCommitPushAndPullRequestOnTheBaseBranchFailsBeforeCommitting() async throws {
        let fixture = try BranchBaseFixture()
        defer { fixture.remove() }
        try fixture.git(fixture.clone, "remote", "set-url", "origin", "https://github.com/fixture/repo.git")
        let gh = try fixture.mockGitHubCLI(defaultBranch: "main")
        let workspace = fixture.root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let thread = Conversation(id: UUID(), title: "Thread", isDraft: false)
        let project = Project(id: UUID(), path: fixture.clone.path, title: "Fixture", conversations: [thread],
                              selectedConversation: thread.id)
        try WorkspaceStore(root: workspace).save(Workspace(projects: [project], selectedProject: project.id,
                                                           welcomeCompleted: true))
        let model = WorkspaceModel(root: workspace, keychainService: UUID().uuidString, readCredential: { _ in nil },
                                   makeProcess: { _, _ in throw WorkspaceError("This fixture does not launch Pi.") },
                                   makeGitHubReader: {
            GitHubReader(directory: $0, environment: ["PATH": gh.path + ":/usr/bin:/bin", "HOME": fixture.root.path])
        })
        defer { model.terminate() }
        let store = GitActionsStore()
        let directory = fixture.clone.path
        let context = GitActionsContext(projectID: project.id, threadID: thread.id, directory: directory, name: "Fixture")
        let head = try fixture.git(fixture.clone, "rev-parse", "HEAD")

        try fixture.write("change\n", "README.md", in: fixture.clone)
        store.refresh(directory)
        try await until { store.reads[directory]?.status?.hasWorkingTreeChanges == true }
        // "Continue on main" in the default-branch dialog.
        XCTAssertTrue(store.run(.commitPushPullRequest, context: context, model: model, commitMessage: "Edit readme",
                                skipDefaultBranchPrompt: true))
        try await until { store.runs[directory] == nil && !model.toasts.toasts.isEmpty }
        XCTAssertEqual(model.toasts.toasts.first?.title, String(localized: "Action failed"))
        XCTAssertEqual(model.toasts.toasts.first?.description,
                       String(localized: "\("main") is the base branch. Check out a feature branch to create a PR."))
        XCTAssertEqual(try fixture.git(fixture.clone, "rev-parse", "HEAD"), head, "Nothing was committed.")
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out", file: file, line: line)
    }
}

/// A bare `remote` with `main` and `release/1.2`, and a `clone` of it on `main` with `origin/HEAD` set.
private struct BranchBaseFixture {
    let root: URL
    let remote: URL
    let clone: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("branch-base-\(UUID())")
        remote = root.appendingPathComponent("remote.git")
        clone = root.appendingPathComponent("clone")
        do {
            try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
            try git(root, "init", "-q", "--bare", "-b", "main", remote.path)
            try git(clone, "init", "-q", "-b", "main")
            for (key, value) in [("user.name", "Branch Base Fixture"), ("user.email", "fixture@example.invalid"),
                                 ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null"), ("push.default", "simple")] {
                try git(clone, "config", key, value)
            }
            try write("one\n", "README.md", in: clone)
            try git(clone, "add", "README.md")
            try git(clone, "commit", "-qm", "Root")
            try git(clone, "remote", "add", "origin", remote.path)
            try git(clone, "push", "-q", "-u", "origin", "main")
            try git(clone, "switch", "-q", "-c", "release/1.2")
            try write("release\n", "RELEASE.md", in: clone)
            try git(clone, "add", "RELEASE.md")
            try git(clone, "commit", "-qm", "Release")
            try git(clone, "push", "-q", "-u", "origin", "release/1.2")
            try git(clone, "switch", "-q", "main")
            try git(clone, "remote", "set-head", "origin", "main")
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    /// A thread's worktree on a new branch, made as WorkspaceModel makes one.
    func worktree(_ git: GitWorkspace, branch: String, base: String, fromRemote: Bool = false) async throws -> String {
        let target = root.appendingPathComponent("worktrees/\(UUID().uuidString)").path
        let checkout = try await git.pinWorktree(at: target, branch: branch, base: base, owner: UUID(),
                                                 startFromRemote: fromRemote)
        return try await git.createWorktreeRecordingBase(checkout)
    }

    /// A `gh` that knows the repository's default branch and finds no open pull requests.
    func mockGitHubCLI(defaultBranch: String) throws -> URL {
        let folder = root.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("gh")
        try """
        #!/bin/sh
        case "$1" in
          repo) printf '{"defaultBranchRef":{"name":"\(defaultBranch)"}}' ;;
          api) printf '[]' ;;
          *) exit 1 ;;
        esac
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return folder
    }

    func write(_ value: String, _ path: String, in directory: URL) throws {
        let url = directory.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try value.write(to: url, atomically: true, encoding: .utf8)
    }

    @discardableResult
    func git(_ directory: URL, _ args: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path, "-c", "init.defaultBranch=main", "-c", "core.hooksPath=/dev/null",
                             "-c", "user.name=Branch Base Fixture", "-c", "user.email=fixture@example.invalid",
                             "-c", "commit.gpgsign=false"] + args
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw WorkspaceError("Fixture git \(args) failed.") }
        return String(decoding: output, as: UTF8.self)
    }
}

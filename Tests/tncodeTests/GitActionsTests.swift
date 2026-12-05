import Foundation
import XCTest
@testable import tncode

/// Thread details' Git actions: T3 Code's quick action table, the chevron menu, the default-branch dialog, the
/// feature-branch name, and the Git commands against throwaway repositories. No windows.
@MainActor
final class GitActionsTests: XCTestCase {
    private func status(ref: String? = "topic", changes: Bool = false, upstream: Bool = false, remote: Bool = true,
                        ahead: Int = 0, behind: Int = 0, aheadOfDefault: Int? = nil, onDefault: Bool = false,
                        openPR: Bool = false) -> GitActionsStatus {
        GitActionsStatus(refName: ref, isDefaultRef: onDefault, hasWorkingTreeChanges: changes,
                         files: changes ? [.init(path: "a.txt", insertions: 1, deletions: 0)] : [],
                         hasUpstream: upstream, hasPrimaryRemote: remote, aheadCount: ahead, behindCount: behind,
                         aheadOfDefaultCount: aheadOfDefault ?? (onDefault ? 0 : ahead), hasOpenPullRequest: openPR)
    }

    // MARK: Quick action

    func testQuickActionWithChanges() {
        XCTAssertEqual(GitQuickAction.resolve(status(changes: true, upstream: true), busy: false).kind,
                       .run(.commitPushPullRequest))
        XCTAssertEqual(GitQuickAction.resolve(status(changes: true, upstream: true), busy: false).label,
                       String(localized: "Commit, push & PR"))
        XCTAssertEqual(GitQuickAction.resolve(status(changes: true, upstream: true, onDefault: true), busy: false).kind,
                       .run(.commitPush))
        XCTAssertEqual(GitQuickAction.resolve(status(changes: true, upstream: true, openPR: true), busy: false).kind,
                       .run(.commitPush))
        // Behind its upstream, or with nowhere to push, it only commits.
        XCTAssertEqual(GitQuickAction.resolve(status(changes: true, upstream: true, behind: 2), busy: false).kind,
                       .run(.commit))
        XCTAssertEqual(GitQuickAction.resolve(status(changes: true, upstream: false, remote: false), busy: false).kind,
                       .run(.commit))
        XCTAssertEqual(GitQuickAction.resolve(status(changes: true, upstream: false, remote: true), busy: false).kind,
                       .run(.commitPushPullRequest))
    }

    func testQuickActionOnACleanTrackedBranch() {
        let diverged = GitQuickAction.resolve(status(upstream: true, ahead: 1, behind: 1), busy: false)
        XCTAssertEqual(diverged.kind, .hint)
        XCTAssertTrue(diverged.disabled)
        XCTAssertEqual(diverged.label, String(localized: "Sync ref"))
        XCTAssertEqual(diverged.hint, String(localized: "Branch has diverged from upstream. Rebase/merge first."))
        XCTAssertEqual(GitQuickAction.resolve(status(upstream: true, behind: 3), busy: false).kind, .pull)
        XCTAssertEqual(GitQuickAction.resolve(status(upstream: true, ahead: 2), busy: false).kind, .run(.createPullRequest))
        XCTAssertEqual(GitQuickAction.resolve(status(upstream: true, ahead: 2), busy: false).label,
                       String(localized: "Push & create PR"))
        XCTAssertEqual(GitQuickAction.resolve(status(upstream: true, ahead: 2, onDefault: true), busy: false).kind,
                       .run(.push))
        XCTAssertEqual(GitQuickAction.resolve(status(upstream: true, ahead: 2, openPR: true), busy: false).kind,
                       .run(.push))
        // Pushed already but no pull request yet: Create PR.
        let create = GitQuickAction.resolve(status(upstream: true, aheadOfDefault: 4), busy: false)
        XCTAssertEqual(create.kind, .run(.createPullRequest))
        XCTAssertEqual(create.label, String(localized: "Create PR"))
        XCTAssertEqual(create.icon, .pullRequest)
        let upToDate = String(localized: "Branch is up to date. No action needed.")
        XCTAssertEqual(GitQuickAction.resolve(status(upstream: true, aheadOfDefault: 4, openPR: true), busy: false).hint,
                       upToDate)
        XCTAssertEqual(GitQuickAction.resolve(status(upstream: true), busy: false).hint, upToDate)
        XCTAssertEqual(GitQuickAction.resolve(status(upstream: true), busy: false).icon, .commit)
    }

    func testQuickActionWithoutAnUpstream() {
        XCTAssertEqual(GitQuickAction.resolve(status(ahead: 1), busy: false).kind, .run(.createPullRequest))
        XCTAssertEqual(GitQuickAction.resolve(status(ahead: 1, onDefault: true), busy: false).kind, .run(.push))
        let nothing = GitQuickAction.resolve(status(), busy: false)
        XCTAssertTrue(nothing.disabled)
        XCTAssertEqual(nothing.label, String(localized: "Push"))
        XCTAssertEqual(nothing.icon, .push)
        XCTAssertEqual(nothing.hint, String(localized: "No local commits to push."))
        XCTAssertEqual(GitQuickAction.resolve(status(openPR: true), busy: false).hint,
                       String(localized: "Branch is up to date. No action needed."))
        let publish = GitQuickAction.resolve(status(remote: false), busy: false)
        XCTAssertEqual(publish.kind, .publish)
        XCTAssertEqual(publish.label, String(localized: "Publish repository"))
    }

    func testQuickActionHints() {
        let detached = GitQuickAction.resolve(status(ref: nil, changes: true), busy: false)
        XCTAssertTrue(detached.disabled)
        XCTAssertEqual(detached.label, String(localized: "Commit"))
        XCTAssertEqual(detached.hint, String(localized: "Create and checkout a ref before pushing or opening a pull request."))
        XCTAssertEqual(GitQuickAction.resolve(status(changes: true), busy: true).hint,
                       String(localized: "Git action in progress."))
        XCTAssertEqual(GitQuickAction.resolve(nil, busy: false).hint, String(localized: "Git status is unavailable."))
        XCTAssertEqual(GitQuickAction.resolve(status(upstream: true, behind: 1), busy: false).icon, .pull)
        XCTAssertEqual(GitQuickAction.resolve(status(upstream: true, ahead: 1, behind: 1), busy: false).icon, .info)
    }

    // MARK: Menu

    func testMenuItemsAndTheirReasons() {
        func reasons(_ status: GitActionsStatus?, busy: Bool = false) -> [GitActionMenuItem.ID: String?] {
            Dictionary(uniqueKeysWithValues: GitActionMenuItem.items(status, busy: busy).map {
                ($0.id, $0.disabledReason(status, busy: busy))
            })
        }
        XCTAssertEqual(GitActionMenuItem.items(nil, busy: false), [])
        // Without a remote only Commit is offered; with an open pull request there is no Create PR.
        XCTAssertEqual(GitActionMenuItem.items(status(remote: false), busy: false).map(\.id), [.commit])
        XCTAssertEqual(GitActionMenuItem.items(status(openPR: true), busy: false).map(\.id), [.commit, .push])

        let ready = status(changes: true, upstream: true, ahead: 2)
        XCTAssertEqual(reasons(ready), [.commit: nil, .push: nil, .pullRequest: nil])

        let clean = reasons(status(upstream: true))
        XCTAssertEqual(clean[.commit], String(localized: "Worktree is clean. Make changes before committing."))
        XCTAssertEqual(clean[.push], String(localized: "No local commits to push."))
        XCTAssertEqual(clean[.pullRequest], String(localized: "No local commits to include in a pull request."))

        let behind = reasons(status(upstream: true, ahead: 1, behind: 1))
        XCTAssertEqual(behind[.push], String(localized: "Branch is behind upstream. Pull/rebase before pushing."))
        XCTAssertEqual(behind[.pullRequest],
                       String(localized: "Branch is behind upstream. Pull/rebase before creating a pull request."))

        let detached = reasons(status(ref: nil, ahead: 1))
        XCTAssertEqual(detached[.push], String(localized: "Detached HEAD: check out a branch before pushing."))
        XCTAssertEqual(detached[.pullRequest],
                       String(localized: "Detached HEAD: check out a branch before creating a pull request."))

        let busy = reasons(ready, busy: true)
        XCTAssertEqual(Set(busy.values.compactMap { $0 }), [String(localized: "Git action in progress.")])
        // A branch with no upstream can still be pushed and opened as a pull request when there is a remote.
        XCTAssertEqual(reasons(status(ahead: 1)), [.commit: String(localized: "Worktree is clean. Make changes before committing."),
                                                   .push: nil, .pullRequest: nil])
    }

    func testMenuNoticesAndContent() {
        XCTAssertEqual(GitActionsMenuNotice(status(ref: nil)), .detached)
        XCTAssertEqual(GitActionsMenuNotice(status(upstream: true, behind: 2)), .behind)
        XCTAssertNil(GitActionsMenuNotice(status(upstream: true, ahead: 1, behind: 2)))
        XCTAssertNil(GitActionsMenuNotice(status(changes: true, upstream: true, behind: 2)))
        let cleanItems = GitActionMenuItem.items(status(upstream: true), busy: false)
        XCTAssertFalse(GitActionMenuItem.menuHasContent(cleanItems, notice: nil, statusError: nil))
        XCTAssertTrue(GitActionMenuItem.menuHasContent(cleanItems, notice: .behind, statusError: nil))
        XCTAssertTrue(GitActionMenuItem.menuHasContent(cleanItems, notice: nil, statusError: "index.lock"))
        XCTAssertTrue(GitActionMenuItem.menuHasContent(GitActionMenuItem.items(status(changes: true), busy: false),
                                                       notice: nil, statusError: nil))
    }

    // MARK: Default branch

    func testDefaultBranchConfirmation() {
        XCTAssertFalse(GitStackedAction.commit.needsDefaultBranchConfirmation(onDefaultBranch: true))
        for action in [GitStackedAction.push, .createPullRequest, .commitPush, .commitPushPullRequest] {
            XCTAssertTrue(action.needsDefaultBranchConfirmation(onDefaultBranch: true))
            XCTAssertFalse(action.needsDefaultBranchConfirmation(onDefaultBranch: false))
        }
        let commitPush = GitDefaultBranchConfirmation(action: .commitPush, branch: "main", includesCommit: true,
                                                      hasWorkingTreeChanges: true)
        XCTAssertEqual(commitPush.title, String(localized: "Commit & push to default ref?"))
        XCTAssertEqual(commitPush.continueLabel, String(localized: "Commit & push to \("main")"))
        XCTAssertNil(commitPush.featureBranchBlocker)
        let push = GitDefaultBranchConfirmation(action: .push, branch: "main", includesCommit: false,
                                                hasWorkingTreeChanges: true)
        XCTAssertEqual(push.title, String(localized: "Push to default ref?"))
        XCTAssertEqual(push.continueLabel, String(localized: "Push to \("main")"))
        XCTAssertEqual(push.featureBranchBlocker,
                       String(localized: "This action doesn't commit your changes, so a feature branch can't be named. Create a branch yourself or continue on \("main")."))
        let clean = GitDefaultBranchConfirmation(action: .createPullRequest, branch: "main", includesCommit: false,
                                                 hasWorkingTreeChanges: false)
        XCTAssertEqual(clean.title, String(localized: "Push & create PR from default ref?"))
        XCTAssertEqual(clean.featureBranchBlocker,
                       String(localized: "There are no changes to commit, so a feature branch can't be named. Create a branch yourself or continue on \("main")."))
        let all = GitDefaultBranchConfirmation(action: .commitPushPullRequest, branch: "main", includesCommit: true,
                                               hasWorkingTreeChanges: true)
        XCTAssertEqual(all.title, String(localized: "Commit, push & create PR from default ref?"))
        XCTAssertEqual(all.continueLabel, String(localized: "Commit, push & create PR"))
    }

    // MARK: Names and text

    func testFeatureBranchNames() {
        XCTAssertEqual(GitFeatureBranch.sanitized("Add login form"), "feature/add-login-form")
        XCTAssertEqual(GitFeatureBranch.sanitized("fix(ui): Crème brûlée's button!"), "feature/fix-ui-creme-brulees-button")
        XCTAssertEqual(GitFeatureBranch.sanitized("chore/update deps"), "chore/update-deps")
        XCTAssertEqual(GitFeatureBranch.sanitized("ログインを直す"), "feature/update")
        XCTAssertEqual(GitFeatureBranch.sanitized(String(repeating: "a", count: 80)).count, "feature/".count + 64)
        XCTAssertEqual(GitFeatureBranch.resolve(existing: ["main"], preferred: "Add login form"), "feature/add-login-form")
        XCTAssertEqual(GitFeatureBranch.resolve(existing: ["main", "feature/add-login-form"], preferred: "Add login form"),
                       "feature/add-login-form-2")
        XCTAssertEqual(GitFeatureBranch.resolve(existing: ["feature/add-login-form", "feature/add-login-form-2"],
                                                preferred: "Add login form"), "feature/add-login-form-3")
        // An existing branch named like the folder pushes the new one under a free folder name.
        XCTAssertEqual(GitFeatureBranch.resolve(existing: ["feature"], preferred: "Add login form"), "feature-2/add-login-form")
        XCTAssertEqual(GitFeatureBranch.resolve(existing: [], preferred: nil), "feature/update")
    }

    func testCommitMessageAndProgressText() {
        XCTAssertNil(GitCommitMessage("  \n "))
        let message = GitCommitMessage("Subject line\r\n\r\nBody one\nBody two\n")
        XCTAssertEqual(message?.subject, "Subject line")
        XCTAssertEqual(message?.body, "Body one\nBody two")
        XCTAssertEqual(message?.text, "Subject line\n\nBody one\nBody two")
        XCTAssertEqual(GitActionProgress.lastLine(of: "To origin\n   abc..def  main -> main\n\n"), "abc..def  main -> main")
        XCTAssertEqual(GitActionProgress.lastLine(of: "Writing objects:  50%\rWriting objects: 100%\r"), "Writing objects: 100%")
        XCTAssertNil(GitActionProgress.lastLine(of: "\n \n"))
        let start = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(GitActionProgress.elapsed(since: start, now: start.addingTimeInterval(12)), String(localized: "\(12)s"))
        XCTAssertEqual(GitActionProgress.elapsed(since: start, now: start.addingTimeInterval(184)),
                       String(localized: "\(3)m \(4)s"))
        let pull = GitActionProgress(operation: .pull, label: "x", phaseStartedAt: start, lastOutputLine: "From origin")
        XCTAssertNil(pull.output)
    }

    // MARK: Git commands

    func testStatusReadsBranchUpstreamAndChanges() async throws {
        let fixture = try GitActionsFixture()
        defer { fixture.remove() }
        let git = GitWorkspace(path: fixture.clone.path)

        let outside = try fixture.folder("plain")
        let notRepo = try await GitWorkspace(path: outside.path).actionsStatus()
        XCTAssertFalse(notRepo.isRepo)

        var status = try await git.actionsStatus()
        XCTAssertTrue(status.isRepo)
        XCTAssertEqual(status.refName, "main")
        XCTAssertTrue(status.isDefaultRef)
        XCTAssertTrue(status.hasUpstream)
        XCTAssertTrue(status.hasPrimaryRemote)
        XCTAssertFalse(status.hasWorkingTreeChanges)
        XCTAssertEqual([status.aheadCount, status.behindCount, status.aheadOfDefaultCount], [0, 0, 0])
        XCTAssertEqual(GitQuickAction.resolve(status, busy: false).hint, String(localized: "Branch is up to date. No action needed."))

        try fixture.write("one\ntwo\nthree\n", "README.md", in: fixture.clone)
        try fixture.write("new\n", "notes/new file.txt", in: fixture.clone)
        status = try await git.actionsStatus()
        XCTAssertTrue(status.hasWorkingTreeChanges)
        XCTAssertEqual(status.files, [.init(path: "notes/new file.txt", insertions: 0, deletions: 0),
                                      .init(path: "README.md", insertions: 2, deletions: 0)])
        XCTAssertEqual(GitQuickAction.resolve(status, busy: false).kind, .run(.commitPush))

        try fixture.git(fixture.clone, "add", "--all")
        try fixture.git(fixture.clone, "commit", "-qm", "Local work")
        status = try await git.actionsStatus()
        XCTAssertEqual(status.aheadCount, 1)
        XCTAssertEqual(GitQuickAction.resolve(status, busy: false).kind, .run(.push))

        try fixture.git(fixture.clone, "switch", "-q", "-c", "topic")
        try fixture.write("topic\n", "topic.txt", in: fixture.clone)
        try fixture.git(fixture.clone, "add", "topic.txt")
        try fixture.git(fixture.clone, "commit", "-qm", "Topic work")
        status = try await git.actionsStatus()
        XCTAssertEqual(status.refName, "topic")
        XCTAssertFalse(status.isDefaultRef)
        XCTAssertFalse(status.hasUpstream)
        // Without an upstream the branch counts its commits past origin/main.
        XCTAssertEqual(status.aheadCount, 2)
        XCTAssertEqual(status.aheadOfDefaultCount, 2)
        XCTAssertEqual(GitQuickAction.resolve(status, busy: false).kind, .run(.createPullRequest))

        try fixture.git(fixture.clone, "switch", "-q", "--detach")
        status = try await git.actionsStatus()
        XCTAssertNil(status.refName)
        XCTAssertEqual(GitActionsMenuNotice(status), .detached)
    }

    func testPushSetsTheUpstreamAndPullFastForwards() async throws {
        let fixture = try GitActionsFixture()
        defer { fixture.remove() }
        let git = GitWorkspace(path: fixture.clone.path)
        try fixture.git(fixture.clone, "switch", "-q", "-c", "topic")
        try fixture.write("topic\n", "topic.txt", in: fixture.clone)
        try fixture.git(fixture.clone, "add", "topic.txt")
        try fixture.git(fixture.clone, "commit", "-qm", "Topic work")

        let pushed = try await git.pushCurrentBranch()
        XCTAssertEqual(pushed, GitPushResult(branch: "topic", upstream: "origin/topic"))
        XCTAssertEqual(try fixture.git(fixture.remote, "rev-parse", "topic"), try fixture.git(fixture.clone, "rev-parse", "HEAD"))
        var status = try await git.actionsStatus()
        XCTAssertTrue(status.hasUpstream)
        XCTAssertEqual(status.aheadCount, 0)
        XCTAssertEqual(status.aheadOfDefaultCount, 1)

        // Another checkout moves topic on; this one is behind and pulls it.
        let other = fixture.root.appendingPathComponent("other")
        try fixture.git(fixture.root, "clone", "-q", "--branch", "topic", fixture.remote.path, other.path)
        try fixture.configure(other)
        try fixture.write("more\n", "more.txt", in: other)
        try fixture.git(other, "add", "more.txt")
        try fixture.git(other, "commit", "-qm", "More")
        try fixture.git(other, "push", "-q")
        try fixture.git(fixture.clone, "fetch", "-q")
        status = try await git.actionsStatus()
        XCTAssertEqual(status.behindCount, 1)
        XCTAssertEqual(GitQuickAction.resolve(status, busy: false).kind, .pull)
        XCTAssertEqual(GitActionsMenuNotice(status), .behind)

        let pulled = try await git.pullFastForward()
        XCTAssertEqual(pulled, GitPullResult(refName: "topic", upstream: "origin/topic", pulled: true))
        let again = try await git.pullFastForward()
        XCTAssertFalse(again.pulled)

        try fixture.git(fixture.clone, "switch", "-q", "-c", "lonely")
        try fixture.git(fixture.clone, "remote", "remove", "origin")
        do {
            _ = try await git.pushCurrentBranch()
            XCTFail("Pushed without a remote")
        } catch {
            XCTAssertEqual(error.localizedDescription,
                           String(localized: "Cannot push because no git remote is configured for this repository."))
        }
    }

    func testFeatureBranchAndInit() async throws {
        let fixture = try GitActionsFixture()
        defer { fixture.remove() }
        let git = GitWorkspace(path: fixture.clone.path)
        try fixture.write("changed\n", "README.md", in: fixture.clone)
        let first = try await git.checkOutFeatureBranch(named: "Update the readme")
        XCTAssertEqual(first, "feature/update-the-readme")
        let current = try await git.currentBranch()
        XCTAssertEqual(current, "feature/update-the-readme")
        // The change comes along to the new branch.
        let status = try await git.actionsStatus()
        XCTAssertEqual(status.files.map(\.path), ["README.md"])
        try fixture.git(fixture.clone, "switch", "-q", "main")
        let second = try await git.checkOutFeatureBranch(named: "Update the readme")
        XCTAssertEqual(second, "feature/update-the-readme-2")

        let folder = try fixture.folder("new project")
        let fresh = GitWorkspace(path: folder.path)
        let before = try await fresh.isInsideWorkTree()
        XCTAssertFalse(before)
        try await fresh.initRepository()
        let after = try await fresh.isInsideWorkTree()
        XCTAssertTrue(after)
    }

    func testPublishAddsTheRemoteAndPushesWhenThereIsACommit() async throws {
        let fixture = try GitActionsFixture()
        defer { fixture.remove() }
        XCTAssertFalse(GitActionMenuItem.canPublish(status()))
        XCTAssertTrue(GitActionMenuItem.canPublish(status(remote: false)))
        XCTAssertFalse(GitActionMenuItem.canPublish(.notRepository))
        XCTAssertTrue(GitActionMenuItem.menuHasContent([], notice: nil, statusError: nil, canPublish: true))

        let published = fixture.root.appendingPathComponent("published.git")
        try fixture.git(fixture.root, "init", "-q", "--bare", "-b", "main", published.path)
        let repository = GitHubPublishedRepository(nameWithOwner: "fixture/published",
                                                   url: try XCTUnwrap(URL(string: "https://github.com/fixture/published")),
                                                   cloneURL: published.path, sshURL: "git@github.invalid:fixture/published.git")
        let project = try fixture.folder("project")
        try fixture.git(project, "init", "-q", "-b", "main")
        try fixture.configure(project)
        let git = GitWorkspace(path: project.path)
        let empty = try await git.publish(to: repository, remoteName: "origin", using: .https)
        XCTAssertEqual(empty, GitPublishResult(repository: repository, remoteName: "origin", branch: "main", pushed: false))
        XCTAssertEqual(try fixture.git(project, "remote", "get-url", "origin").trimmingCharacters(in: .newlines), published.path)

        try fixture.git(project, "remote", "remove", "origin")
        try fixture.write("hello\n", "README.md", in: project)
        try fixture.git(project, "add", "README.md")
        try fixture.git(project, "commit", "-qm", "First")
        let pushed = try await git.publish(to: repository, remoteName: "upstream", using: .https)
        XCTAssertEqual(pushed, GitPublishResult(repository: repository, remoteName: "upstream", branch: "main", pushed: true))
        XCTAssertEqual(try fixture.git(published, "rev-parse", "main"), try fixture.git(project, "rev-parse", "HEAD"))
        let status = try await git.actionsStatus()
        XCTAssertTrue(status.hasUpstream)
        XCTAssertTrue(status.hasPrimaryRemote)
    }

    func testCommitAndPushRunsAsOneActionAndAsksBeforeTheDefaultBranch() async throws {
        let fixture = try GitActionsFixture()
        defer { fixture.remove() }
        let workspace = fixture.root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let thread = Conversation(id: UUID(), title: "Thread", isDraft: false)
        let project = Project(id: UUID(), path: fixture.clone.path, title: "Fixture", conversations: [thread],
                              selectedConversation: thread.id)
        try WorkspaceStore(root: workspace).save(Workspace(projects: [project], selectedProject: project.id,
                                                           welcomeCompleted: true))
        let model = WorkspaceModel(root: workspace, keychainService: UUID().uuidString, readCredential: { _ in nil }) { _, _ in
            throw WorkspaceError("This fixture does not launch Pi.")
        }
        defer { model.terminate() }
        let store = GitActionsStore()
        let directory = fixture.clone.path
        let context = GitActionsContext(projectID: project.id, threadID: thread.id, directory: directory, name: "Fixture")

        try fixture.write("default branch change\n", "README.md", in: fixture.clone)
        store.refresh(directory)
        try await until { store.reads[directory]?.status?.hasWorkingTreeChanges == true }
        XCTAssertFalse(store.run(.commitPush, context: context, model: model, commitMessage: "Edit readme"))
        let asked = try XCTUnwrap(store.confirmation)
        XCTAssertEqual(asked.confirmation.title, String(localized: "Commit & push to default ref?"))
        XCTAssertEqual(asked.confirmation.commitMessage, "Edit readme")
        XCTAssertTrue(store.runs.isEmpty)
        store.confirmation = nil

        try fixture.git(fixture.clone, "switch", "-q", "-c", "topic")
        store.refresh(directory)
        try await until { store.reads[directory]?.status?.refName == "topic" }
        XCTAssertTrue(store.run(.commitPush, context: context, model: model, commitMessage: "Edit readme\n\nWith a body"))
        XCTAssertNotNil(store.runs[directory])
        try await until { store.runs[directory] == nil }
        let head = try fixture.git(fixture.clone, "rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(store.successes[directory]?.title, String(localized: "Pushed \(String(head.prefix(7))) to \("origin/topic")"))
        XCTAssertEqual(store.successes[directory]?.description, "Edit readme")
        XCTAssertEqual(try fixture.git(fixture.clone, "log", "-1", "--format=%B").trimmingCharacters(in: .whitespacesAndNewlines),
                       "Edit readme\n\nWith a body")
        XCTAssertEqual(try fixture.git(fixture.remote, "rev-parse", "topic").trimmingCharacters(in: .whitespacesAndNewlines), head)
        try await until { store.reads[directory]?.status?.hasUpstream == true }
        XCTAssertTrue(model.toasts.toasts.isEmpty)
    }

    func testAFailedPullLeavesAStickyToastForItsThreadOnly() async throws {
        let fixture = try GitActionsFixture()
        defer { fixture.remove() }
        let workspace = fixture.root.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let thread = Conversation(id: UUID(), title: "Thread", isDraft: false)
        let project = Project(id: UUID(), path: fixture.clone.path, title: "Fixture", conversations: [thread],
                              selectedConversation: thread.id)
        try WorkspaceStore(root: workspace).save(Workspace(projects: [project], selectedProject: project.id,
                                                           welcomeCompleted: true))
        let model = WorkspaceModel(root: workspace, keychainService: UUID().uuidString, readCredential: { _ in nil }) { _, _ in
            throw WorkspaceError("This fixture does not launch Pi.")
        }
        defer { model.terminate() }
        let store = GitActionsStore()
        let directory = fixture.clone.path
        let context = GitActionsContext(projectID: project.id, threadID: thread.id, directory: directory, name: "Fixture")

        // A branch without an upstream has nothing to pull from.
        try fixture.git(fixture.clone, "switch", "-q", "-c", "lonely")
        store.pull(context: context, model: model)
        try await until { store.runs[directory] == nil && !model.toasts.toasts.isEmpty }
        let toast = try XCTUnwrap(model.toasts.toasts.first)
        XCTAssertEqual(toast.kind, .error)
        XCTAssertEqual(toast.title, String(localized: "Pull failed"))
        XCTAssertEqual(toast.timeout, 0, "T3 Code keeps a Git failure until it is closed.")
        XCTAssertEqual(toast.threadID, thread.id)
        XCTAssertFalse(toast.description?.isEmpty ?? true)
        XCTAssertEqual(model.toasts.visible(in: thread.id).map(\.id), [toast.id])
        XCTAssertTrue(model.toasts.visible(in: UUID()).isEmpty, "Another thread does not show it.")
        XCTAssertNil(store.successes[directory])
        XCTAssertNil(model.error)
    }

    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out", file: file, line: line)
    }
}

/// A bare `remote` and a `clone` of it on `main` that tracks `origin/main`, with one commit.
private struct GitActionsFixture {
    let root: URL
    let remote: URL
    let clone: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("git-actions-\(UUID())")
        remote = root.appendingPathComponent("remote.git")
        clone = root.appendingPathComponent("clone")
        do {
            try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
            try git(root, "init", "-q", "--bare", "-b", "main", remote.path)
            try git(clone, "init", "-q", "-b", "main")
            try configure(clone)
            try write("one\n", "README.md", in: clone)
            try git(clone, "add", "README.md")
            try git(clone, "commit", "-qm", "Root")
            try git(clone, "remote", "add", "origin", remote.path)
            try git(clone, "push", "-q", "-u", "origin", "main")
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    /// Repository settings, so the user's own config cannot change what the app's Git commands do.
    func configure(_ directory: URL) throws {
        for (key, value) in [("user.name", "Git Actions Fixture"), ("user.email", "fixture@example.invalid"),
                             ("commit.gpgsign", "false"), ("core.hooksPath", "/dev/null"), ("pull.rebase", "false"),
                             ("push.default", "simple")] {
            try git(directory, "config", key, value)
        }
    }

    func folder(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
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
                             "-c", "user.name=Git Actions Fixture", "-c", "user.email=fixture@example.invalid",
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

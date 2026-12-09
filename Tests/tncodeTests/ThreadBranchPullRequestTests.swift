import XCTest
@testable import tncode

/// The pull request found for a thread's branch: kept on the thread for the sidebar and the thread details, refreshed
/// in the background, and settling the thread when it merges (T3 Code's branchPullRequest and ThreadSettlementService).
@MainActor
final class ThreadBranchPullRequestTests: XCTestCase {
    func testSidebarBadgeShowsTheCurrentPullRequestOrTheCountWithTheOverallState() throws {
        XCTAssertNil(SidebarPullRequestBadge([]))

        let merged = try link(41, "merged", finishedAt: 100)
        let single = try XCTUnwrap(SidebarPullRequestBadge([merged]))
        XCTAssertEqual(single.text, "41")
        XCTAssertEqual(single.state, .merged)
        XCTAssertTrue(single.label.contains("#41"))

        let unread = try XCTUnwrap(SidebarPullRequestBadge([ThreadPullRequestLink(reference: reference(44), title: "Saved")]))
        XCTAssertEqual(unread.text, "44")
        XCTAssertNil(unread.state)

        let mixed = try XCTUnwrap(SidebarPullRequestBadge([merged, try link(42, "open")]))
        XCTAssertEqual(mixed.text, "+2")
        XCTAssertEqual(mixed.number, 42, "The only open pull request is the current one.")
        XCTAssertEqual(mixed.state, .open)

        XCTAssertEqual(SidebarPullRequestBadge([try link(43, "draft"), try link(45, "draft")])?.state, .draft)
        let finished = try XCTUnwrap(SidebarPullRequestBadge([merged, try link(46, "closed", finishedAt: 200)]))
        XCTAssertEqual(finished.state, .closed)
        XCTAssertEqual(finished.number, 46, "With none open, the one that finished last is current.")
        XCTAssertEqual(SidebarPullRequestBadge([merged, try link(47, "merged", finishedAt: 50)])?.state, .merged)
    }

    func testSidebarBadgeSumsUpTheCIOfItsUnfinishedPullRequests() throws {
        func checks(_ links: [ThreadPullRequestLink]) -> SidebarPullRequestBadge.Checks? {
            SidebarPullRequestBadge(links)?.checks
        }
        XCTAssertEqual(checks([try link(41, "open", checks: "passed")]), .passed)
        XCTAssertEqual(checks([try link(42, "open", checks: "none")]), .passed, "A pull request without CI passes.")
        XCTAssertEqual(checks([try link(43, "draft", checks: "pending")]), .pending)
        XCTAssertEqual(checks([try link(44, "open", checks: "failed")]), .failed)

        XCTAssertEqual(checks([try link(45, "open", checks: "passed"), try link(46, "open", checks: "pending")]), .pending)
        XCTAssertEqual(checks([try link(47, "open", checks: "pending"), try link(48, "open", checks: "failed")]), .failed,
                       "One failing pull request fails the thread.")

        XCTAssertNil(checks([try link(49, "merged", finishedAt: 100, checks: "failed")]),
                     "A finished pull request's CI no longer matters.")
        XCTAssertEqual(checks([try link(50, "closed", finishedAt: 100, checks: "failed"), try link(51, "open", checks: "passed")]),
                       .passed)
        XCTAssertNil(checks([try link(52, "open", checks: "unknown")]), "CI that could not be read shows nothing.")
        XCTAssertNil(checks([ThreadPullRequestLink(reference: try reference(53), title: "Unread")]))

        let failing = try XCTUnwrap(SidebarPullRequestBadge([try link(54, "open", checks: "failed")]))
        XCTAssertTrue(failing.label.hasSuffix(" · " + String(localized: "Checks failing")))
        let finished = try XCTUnwrap(SidebarPullRequestBadge([try link(55, "merged", finishedAt: 100)]))
        XCTAssertFalse(finished.label.contains(" · "))
    }

    func testOpenBranchPullRequestIsKeptAndItsMergeSettlesTheThreadByDefault() async throws {
        let fixture = try branchFixture(began: date("2026-11-20T12:00:00Z"))
        var now = date("2026-12-01T11:00:00Z")
        let model = fixture.open(now: { now })
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try fixture.setMode("pr-open")
        await model.discoverSelectedPullRequests(try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope)))

        let link = try XCTUnwrap(model.conversation?.pullRequestLinks.first)
        XCTAssertEqual(model.conversation?.pullRequestLinks.count, 1)
        XCTAssertEqual(link.reference.number, 42)
        XCTAssertEqual(link.source, .branch)
        XCTAssertEqual(SidebarPullRequestBadge(try XCTUnwrap(model.conversation).pullRequestLinks)?.state, .open)
        XCTAssertTrue(try fixture.commands().contains { $0.contains("--raw-field head=fixture:fixture-branch") },
                      "A branch pushed without an upstream is looked up by its name on origin.")

        try fixture.setMode("pr-merged")
        now = date("2026-12-02T11:00:00Z")
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.pullRequestLinks.first?.snapshot?.state, .merged)
        XCTAssertEqual(model.conversation?.threadShelf, .settled)
    }

    func testBranchPullRequestFoundAfterItMergedStillSettlesTheThread() async throws {
        let fixture = try branchFixture(began: date("2026-11-20T12:00:00Z"))
        let model = fixture.open(now: { self.date("2026-12-02T11:00:00Z") })
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try fixture.setMode("pr-merged")
        await model.discoverSelectedPullRequests(try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope)))

        let link = try XCTUnwrap(model.conversation?.pullRequestLinks.first)
        XCTAssertEqual(link.source, .branch)
        XCTAssertEqual(link.snapshot?.state, .merged)
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.threadShelf, .settled)
    }

    func testMergedPullRequestFromBeforeTheThreadBeganIsNotTaken() async throws {
        let fixture = try branchFixture(began: date("2026-12-05T12:00:00Z"))
        let model = fixture.open(now: { self.date("2026-12-06T11:00:00Z") })
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try fixture.setMode("pr-merged")
        await model.discoverSelectedPullRequests(try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope)))

        XCTAssertEqual(model.conversation?.pullRequestLinks.isEmpty, true)
        XCTAssertTrue(model.selectedPullRequestLinks(in: scope).isEmpty)
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.threadShelf, .active)
    }

    func testDraftShowsButDoesNotKeepItsBranchPullRequest() async throws {
        let fixture = try ThreadGitHubFixture()
        try fixture.checkOutBranch("fixture-branch")
        let model = fixture.open()
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try fixture.setMode("pr-open")
        await model.discoverSelectedPullRequests(try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope)))
        XCTAssertEqual(model.conversation?.isDraft, true)
        XCTAssertEqual(model.conversation?.pullRequestLinks.isEmpty, true)
        XCTAssertEqual(model.selectedPullRequestLinks(in: scope).map(\.reference.number), [42])
    }

    func testRemovedBranchPullRequestIsNotAddedBack() async throws {
        let fixture = try branchFixture(began: date("2026-11-20T12:00:00Z"))
        let model = fixture.open(now: { self.date("2026-12-01T11:00:00Z") })
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try fixture.setMode("pr-open")
        await model.discoverSelectedPullRequests(try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope)))
        let link = try XCTUnwrap(model.conversation?.pullRequestLinks.first)
        try model.unlinkPullRequest(link.reference, in: scope)

        model.selectConversation(fixture.secondThread, in: scope.projectID)
        model.selectConversation(scope.threadID, in: scope.projectID)
        await model.discoverSelectedPullRequests(try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope)))
        XCTAssertEqual(model.conversation?.pullRequestLinks.isEmpty, true)
        XCTAssertTrue(model.selectedPullRequestLinks(in: scope).isEmpty)
    }

    func testDefaultBranchHasNoBranchPullRequest() async throws {
        let fixture = try branchFixture(branch: "main", began: date("2026-11-20T12:00:00Z"))
        let model = fixture.open(now: { self.date("2026-12-01T11:00:00Z") })
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try fixture.setMode("pr-open")
        await model.discoverSelectedPullRequests(try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope)))
        XCTAssertEqual(model.conversation?.pullRequestLinks.isEmpty, true)
        XCTAssertFalse(try fixture.commands().contains { $0.contains("/pulls ") })
    }

    // MARK: Fixtures

    private func branchFixture(branch: String = "fixture-branch", began: Date) throws -> ThreadGitHubFixture {
        let fixture = try ThreadGitHubFixture()
        try fixture.checkOutBranch(branch)
        try saveThread(fixture) {
            $0.isDraft = false
            $0.lastActiveAt = began
        }
        return fixture
    }

    private func saveThread(_ fixture: ThreadGitHubFixture, _ edit: (inout Conversation) -> Void) throws {
        let store = try WorkspaceStore(root: fixture.workspace)
        var workspace = try store.load()
        edit(&workspace.projects[0].conversations[0])
        try store.save(workspace)
    }

    private func reference(_ number: Int) throws -> GitHubPullRequestReference {
        try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/workspace/pull/\(number)"))
    }

    private func link(_ number: Int, _ state: String, finishedAt: TimeInterval? = nil,
                      checks: String = "none") throws -> ThreadPullRequestLink {
        var link = ThreadPullRequestLink(reference: try reference(number), title: "Pull request \(number)")
        let terminal = finishedAt.map { ",\"terminalAt\":\($0)" } ?? ""
        link.snapshot = try JSONDecoder().decode(ThreadPullRequestSnapshot.self, from: Data(
            "{\"title\":\"Pull request \(number)\",\"state\":\"\(state)\",\"checks\":\"\(checks)\",\"readAt\":0\(terminal)}".utf8
        ))
        link.linkedAt = Date(timeIntervalSinceReferenceDate: 0)
        return link
    }

    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
}

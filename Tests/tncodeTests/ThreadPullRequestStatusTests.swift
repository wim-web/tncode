import XCTest
@testable import tncode

@MainActor
final class ThreadPullRequestStatusTests: XCTestCase {
    func testTerminalJobDetectionIncludesBackgroundChildrenUntilTheyFinish() throws {
        let shell = Process()
        let input = Pipe()
        let ready = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "exec 3<&0; /bin/cat <&3 >/dev/null & printf r; wait"]
        shell.standardInput = input
        shell.standardOutput = ready
        try shell.run()
        XCTAssertEqual(ready.fileHandleForReading.readData(ofLength: 1), Data("r".utf8))
        let pid = shell.processIdentifier
        XCTAssertTrue(TerminalSessionView.shellHasChildren(pid))
        input.fileHandleForWriting.closeFile()
        shell.waitUntilExit()
        XCTAssertFalse(TerminalSessionView.shellHasChildren(pid))
    }

    func testFullURLPreviewsAndLinksTheNamedRepositoryWithoutACheckoutRemote() async throws {
        let fixture = try ThreadGitHubFixture()
        let model = fixture.open()
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        let checkout = try await model.gitHubRepository(in: scope)
        let url = "https://GitHub.com/Fixture/Other/pull/42/files#diff-123"
        let target = try XCTUnwrap(ThreadPullRequestLinkInput(url)?.reference(in: checkout))
        XCTAssertEqual(target.repository.cliName, "github.com/fixture/other")
        XCTAssertEqual(target.number, 42)
        XCTAssertEqual(ThreadPullRequestLinkInput("#42")?.reference(in: checkout)?.repository, checkout)
        XCTAssertNil(ThreadPullRequestLinkInput("#42")?.reference(in: nil))

        fixture.expectedRepository = target.repository.cliName
        try fixture.setRemote("https://example.invalid/fixture/workspace.git")
        try await model.linkPullRequest(url, in: scope, repository: nil)
        let link = try XCTUnwrap(model.conversation?.pullRequestLinks.first)
        XCTAssertEqual(link.reference, target)
        XCTAssertEqual(model.pullRequestStatus(for: link).snapshot?.title, "Update checkout")
        XCTAssertTrue(try XCTUnwrap(fixture.commands().first).hasSuffix("--repo github.com/fixture/other"))
    }

    func testLegacyLinkReportsPendingUnavailableThenCurrentAndStaleWithLatestHead() async throws {
        let fixture = try ThreadGitHubFixture()
        let reference = try XCTUnwrap(ThreadPullRequestLinkInput("https://github.com/fixture/workspace/pull/42")?.reference(in: nil))
        do {
            let store = try WorkspaceStore(root: fixture.workspace)
            var workspace = try store.load()
            workspace.projects[0].conversations[0].linkedPullRequests = [.init(reference: reference, title: "Saved title")]
            try store.save(workspace)
        }

        let model = fixture.open()
        defer { model.terminate() }
        let link = try XCTUnwrap(model.conversation?.pullRequestLinks.first)
        XCTAssertEqual(model.pullRequestStatus(for: link), .pending)

        try fixture.setMode("network")
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.pullRequestStatus(for: link), .unavailable)

        try fixture.setMode("pr-pending")
        await model.pollPullRequestWatches()
        guard case .current(let pending) = model.pullRequestStatus(for: link) else { return XCTFail("Expected current status") }
        XCTAssertEqual(pending.state, .open)
        XCTAssertEqual(pending.checks, .pending)

        try fixture.setMode("updated")
        await model.pollPullRequestWatches()
        guard case .current(let updated) = model.pullRequestStatus(for: link) else { return XCTFail("Expected current status") }
        XCTAssertEqual(updated.title, "Update checkout (updated)")
        XCTAssertEqual(updated.head, String(repeating: "f", count: 40))
        XCTAssertNotEqual(updated.head, pending.head)
        XCTAssertEqual(updated.checks, .passed)
        XCTAssertEqual(model.conversation?.pullRequestLinks.first?.snapshot, updated)

        try fixture.setMode("wrong-repo")
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.pullRequestStatus(for: link), .stale(updated))

        try fixture.setMode("pr-unknown")
        await model.pollPullRequestWatches()
        guard case .current(let unknown) = model.pullRequestStatus(for: link) else { return XCTFail("Expected current status") }
        XCTAssertEqual(unknown.state, .unknown)
        XCTAssertEqual(unknown.checks, .unknown)

        try fixture.setMode("pr-no-checks")
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.pullRequestStatus(for: link).snapshot?.checks, ThreadPullRequestSnapshot.Checks.none)
    }

    func testFullURLCanLinkAndRefreshAfterTheCheckoutIsRemoved() async throws {
        let fixture = try ThreadGitHubFixture()
        let model = fixture.open()
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try FileManager.default.removeItem(at: fixture.checkout)
        await model.discoverSelectedPullRequests(try XCTUnwrap(model.pullRequestDiscoveryRequest(in: scope)))
        XCTAssertTrue(model.selectedPullRequestLinks(in: scope).isEmpty)

        try await model.linkPullRequest("https://github.com/fixture/workspace/pull/42", in: scope, repository: nil)
        let link = try XCTUnwrap(model.selectedPullRequestLinks(in: scope).first)
        XCTAssertEqual(link.source, .manual)
        try fixture.setMode("updated")
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.pullRequestStatus(for: link).snapshot?.title, "Update checkout (updated)")
    }

    func testStaleFullURLReadCannotLinkAfterSwitchingAwayAndBack() async throws {
        let fixture = try ThreadGitHubFixture()
        fixture.expectedRepository = "github.com/fixture/other"
        let model = fixture.open()
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try await fixture.holdRead {
            let task = Task {
                try await model.linkPullRequest("https://github.com/fixture/other/pull/42", in: scope, repository: nil)
            }
            try await fixture.waitForRead()
            model.selectConversation(fixture.secondThread, in: scope.projectID)
            model.selectConversation(scope.threadID, in: scope.projectID)
            try fixture.releaseRead()
            do {
                try await task.value
                XCTFail("The old request linked a pull request")
            } catch is WorkspaceError {}
        }
        XCTAssertTrue(try XCTUnwrap(model.conversation).pullRequestLinks.isEmpty)
    }

    func testMergeSettlementIsOnByDefaultAndResumingKeepsTheThreadActive() async throws {
        let fixture = try activeFixture()
        var now = date("2026-12-01T11:00:00Z")
        let model = fixture.open(now: { now })
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        XCTAssertTrue(ThreadPullRequestPreferences.defaults.settleOnMerge)
        try await model.linkPullRequest("https://github.com/fixture/workspace/pull/42", in: scope, repository: nil)
        let originalActivity = model.conversation?.lastActiveAt
        try model.updateThreadPullRequestPreferences(.init(settleOnMerge: false))
        try fixture.setMode("pr-merged")
        now = date("2026-12-02T11:00:00Z")
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.threadShelf, .active)

        try model.updateThreadPullRequestPreferences(.init(keepPullRequests: true))
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.threadShelf, .settled)
        XCTAssertEqual(model.conversation?.lastActiveAt, originalActivity)
        XCTAssertEqual(model.gitHubScope, scope)
        XCTAssertEqual(model.conversation?.pullRequestLinks.count, 1)

        model.moveConversation(scope.threadID, in: scope.projectID, to: .active)
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.threadShelf, .active)
    }

    func testPanelMergeRefreshesItsBackgroundThreadAndSkipsUnrelatedPRs() async throws {
        let fixture = try activeFixture()
        var now = date("2026-12-01T11:00:00Z")
        let model = fixture.open(now: { now })
        defer { model.terminate() }
        let first = try XCTUnwrap(model.gitHubScope)
        try await model.linkPullRequest("https://github.com/fixture/workspace/pull/42", in: first, repository: nil)
        let merged = try XCTUnwrap(model.conversation?.pullRequestLinks.first?.reference)
        model.selectConversation(fixture.secondThread, in: first.projectID)
        let second = try XCTUnwrap(model.gitHubScope)
        try await model.linkPullRequest("https://github.com/fixture/workspace/pull/43", in: second, repository: nil)
        let before = try fixture.commands().count

        try fixture.setMode("pr-merged")
        now = date("2026-12-02T11:00:00Z")
        await model.pollPullRequestWatches(afterMerging: [merged])

        let thread = try XCTUnwrap(model.project?.conversations.first { $0.id == first.threadID })
        XCTAssertEqual(thread.threadShelf, .settled)
        XCTAssertEqual(thread.pullRequestLinks.first?.snapshot?.state, .merged)
        XCTAssertEqual(model.conversation?.threadShelf, .active)
        let reads = try fixture.commands().dropFirst(before)
        XCTAssertTrue(reads.contains { $0.contains("pr view 42 ") })
        XCTAssertFalse(reads.contains { $0.contains("pr view 43 ") })
    }

    func testPanelMergeDuringAnOlderPollReadsAgainBeforeSettling() async throws {
        let fixture = try activeFixture()
        var now = date("2026-12-01T11:00:00Z")
        let model = fixture.open(now: { now })
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try await model.linkPullRequest("https://github.com/fixture/workspace/pull/42", in: scope, repository: nil)
        let merged = try XCTUnwrap(model.conversation?.pullRequestLinks.first?.reference)
        now = date("2026-12-02T11:00:00Z")
        try await fixture.holdRead {
            let poll = Task { await model.pollPullRequestWatches() }
            try await fixture.waitForRead()
            try fixture.setMode("pr-merged")
            let release = Task { try fixture.releaseRead() }
            await model.pollPullRequestWatches(afterMerging: [merged])
            try await release.value
            await poll.value
        }
        XCTAssertEqual(model.conversation?.threadShelf, .settled)
        XCTAssertEqual(model.conversation?.pullRequestLinks.first?.snapshot?.state, .merged)
    }

    func testDraftAndOtherOpenLinkBlockMergeSettlement() async throws {
        let fixture = try activeFixture()
        var now = date("2026-12-01T11:00:00Z")
        let model = fixture.open(now: { now })
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try await model.linkPullRequest("https://github.com/fixture/workspace/pull/42", in: scope, repository: nil)
        try await model.linkPullRequest("https://github.com/fixture/workspace/pull/43", in: scope, repository: nil)
        let second = try XCTUnwrap(model.conversation?.pullRequestLinks.last)
        let merged = try XCTUnwrap(model.conversation?.pullRequestLinks.first?.reference)
        try model.updateThreadPullRequestPreferences(.init(settleOnMerge: true))
        try fixture.setMode("pr-merged")
        now = date("2026-12-02T11:00:00Z")
        await model.pollPullRequestWatches(afterMerging: [merged])
        XCTAssertEqual(model.conversation?.threadShelf, .active)

        try model.unlinkPullRequest(second.reference, in: scope)
        model.draft = "Unsent follow-up"
        await model.pollPullRequestWatches(afterMerging: [merged])
        XCTAssertEqual(model.conversation?.threadShelf, .active)
        XCTAssertEqual(model.draft, "Unsent follow-up")
        model.draft = ""
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.threadShelf, .settled)
    }

    func testKeepPRSettingExemptsInactivityAndOnlyFreshDatedCloseSettlesWithoutMergeOptIn() async throws {
        let fixture = try activeFixture()
        var now = date("2026-12-01T11:00:00Z")
        let model = fixture.open(now: { now })
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try await model.linkPullRequest("https://github.com/fixture/workspace/pull/42", in: scope, repository: nil)
        try model.updateThreadPullRequestPreferences(.init(settleOnMerge: false, inactivityDays: 7, keepPullRequests: true))
        now = date("2026-12-16T11:00:00Z")
        for mode in ["pr-open", "pr-undated", "pr-merged", "network", "pr-unknown"] {
            try fixture.setMode(mode)
            await model.pollPullRequestWatches()
            XCTAssertEqual(model.conversation?.threadShelf, .active, mode)
        }
        try fixture.setMode("pr-closed")
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.threadShelf, .settled)
    }

    func testDisablingKeepPRSettingLetsInactivitySettleAnOpenLinkedThread() async throws {
        let fixture = try activeFixture()
        let model = fixture.open(now: { self.date("2026-12-02T11:00:00Z") })
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try fixture.setMode("pr-open")
        try await model.linkPullRequest("https://github.com/fixture/workspace/pull/42", in: scope, repository: nil)
        try model.updateThreadPullRequestPreferences(.init(inactivityDays: 7, keepPullRequests: true))
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.threadShelf, .active)

        try model.updateThreadPullRequestPreferences(.init(inactivityDays: 7))
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.threadShelf, .settled)
        XCTAssertEqual(model.conversation?.pullRequestLinks.first?.snapshot?.state, .open)
    }

    func testAlreadyMergedLinkAndPinnedThreadStayOpen() async throws {
        let fixture = try activeFixture()
        let model = fixture.open(now: { self.date("2026-12-02T11:00:00Z") })
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        try fixture.setMode("pr-merged")
        try await model.linkPullRequest("https://github.com/fixture/workspace/pull/42", in: scope, repository: nil)
        try model.updateThreadPullRequestPreferences(.init(settleOnMerge: true))
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.threadShelf, .active)

        model.moveConversation(scope.threadID, in: scope.projectID, to: .pinned)
        try model.updateThreadPullRequestPreferences(.init(settleOnMerge: true, inactivityDays: 1))
        await model.pollPullRequestWatches()
        XCTAssertEqual(model.conversation?.threadShelf, .pinned)
        XCTAssertNotNil(model.conversation?.sidebarPinOrder)
    }

    func testProactivePanelsUseLinkIdentitiesAndRespectPanelChoices() throws {
        let fixture = try ThreadGitHubFixture()
        let model = fixture.open()
        defer { model.terminate() }
        let scope = try XCTUnwrap(model.gitHubScope)
        let first = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/workspace/pull/42"))
        let second = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/other/pull/42"))
        var state = ThreadPullRequestPanelObservation()
        var panel = WorkspaceRightPanelState()

        func observe(_ links: [GitHubPullRequestReference], enabled: Bool = true, running: Bool = false) -> WorkspacePanelTab? {
            state.observe(.init(scope: scope, references: links, enabled: enabled, running: running), panel: panel)
        }

        XCTAssertNil(observe([], enabled: false))
        let single = try XCTUnwrap(observe([first]))
        XCTAssertEqual(single, .pullRequest(first))
        panel.showProactive(single)
        XCTAssertNil(observe([first]))
        XCTAssertEqual(observe([second], enabled: false), .pullRequest(second))

        panel.isOpen = false
        XCTAssertNil(observe([second, first]))
        XCTAssertNil(panel.visibleTab)
        XCTAssertNil(observe([second, first], running: true))
        XCTAssertNil(observe([], running: true))
        XCTAssertEqual(observe([first, second], running: true), .linkedItems)
    }

    private func activeFixture() throws -> ThreadGitHubFixture {
        let fixture = try ThreadGitHubFixture()
        let store = try WorkspaceStore(root: fixture.workspace)
        var workspace = try store.load()
        workspace.projects[0].conversations[0].isDraft = false
        workspace.projects[0].conversations[0].lastActiveAt = date("2026-11-20T12:00:00Z")
        try store.save(workspace)
        return fixture
    }

    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
}

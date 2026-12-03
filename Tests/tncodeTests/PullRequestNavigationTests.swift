import SwiftUI
import XCTest
@testable import tncode

@MainActor
final class PullRequestNavigationTests: XCTestCase {
    func testTranscriptOpensPullRequestInWorkspaceAndPassesOrdinaryLinksThrough() async throws {
        _ = NSApplication.shared
        let fixture = try ThreadGitHubFixture()
        let model = fixture.open()
        defer { model.terminate() }
        model.selectConversation(fixture.secondThread, in: try XCTUnwrap(model.project?.id))

        var external: [URL] = []
        let host = NSHostingView(rootView: WorkspaceView(model: model, chatWidthMode: .comfortable)
            .environment(\.openURL, OpenURLAction { url in
                external.append(url)
                return .handled
            }))
        host.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        host.layoutSubtreeIfNeeded()
        func transcript(in view: NSView) -> TranscriptSelectionSurface.View? {
            if let surface = view as? TranscriptSelectionSurface.View { return surface }
            return view.subviews.lazy.compactMap { transcript(in: $0) }.first
        }
        let openLink = try XCTUnwrap(transcript(in: host)?.openLink)
        let ordinary = try XCTUnwrap(URL(string: "https://example.org/readme"))
        let pr = try XCTUnwrap(URL(string: "https://github.com/fixture/workspace/pull/42"))
        openLink(ordinary)
        openLink(pr)
        XCTAssertEqual(external, [ordinary])
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if try !fixture.commands().isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let command = try XCTUnwrap(fixture.commands().first)
        XCTAssertTrue(command.contains("|pr view 42 --json "), String(command))
        XCTAssertTrue(command.hasSuffix("--repo github.com/fixture/workspace"), String(command))
        XCTAssertTrue(try XCTUnwrap(model.conversation).pullRequestLinks.isEmpty)
    }

    func testPullRequestLinksOpenNativeTabsAtTheLinkedDestination() throws {
        func tab(_ address: String) throws -> WorkspacePanelTab? {
            PullRequestPanelLink(try XCTUnwrap(URL(string: address)))?.panel
        }
        let base = "https://github.com/Team/App/pull/42"
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: base))
        XCTAssertEqual(try tab(base), .pullRequest(reference))
        XCTAssertEqual(try tab(base + "/"), .pullRequest(reference))
        let sha = String(repeating: "a", count: 40)
        let expected: [(String, PullRequestDetailTab)] = [
            ("/files", .code), ("/commits", .timeline), ("/commits/" + sha, .code),
            ("/checks?check_run_id=17", .summary), ("#issuecomment-123", .timeline),
            ("/files#discussion_r12", .timeline), ("/files#diff-1234L1-R2", .code)
        ]
        let session = PullRequestPanelSession(draft: .init())
        for (suffix, destination) in expected {
            let link = try XCTUnwrap(PullRequestPanelLink(XCTUnwrap(URL(string: base + suffix))))
            XCTAssertEqual(link.panel, .pullRequest(reference))
            session.open(link)
            XCTAssertEqual(session.tab, destination, suffix)
            if suffix == "/commits/" + sha { XCTAssertEqual(session.commit, sha) }
        }
        XCTAssertEqual(try tab(base + "/unrecognized"), .browser)
        for url in ["https://github.com/Team/App/issues/42", "https://github.com/Team/App/pull/0",
                    "https://github.com/Team/App/pull/42extra", "https://github.com.example.org/Team/App/pull/42",
                    "https://user@github.com/Team/App/pull/42"] {
            XCTAssertNil(try tab(url), url)
        }
    }

    func testRowIntentAndPanelJoinOneDetailReadAndExplicitRefreshReplacesIt() async throws {
        let fixture = try PullRequestLifecycleTests.Fixture(self)
        try fixture.configure("detailsPanel", ["title": "Before refresh", "body": "Original"])
        try fixture.configure("tabReadDelayMs", 40)
        let panel = PullRequestPanelSession(draft: .init())
        async let hovered = panel.read(fixture.reference, in: fixture.reader)
        async let opened = panel.read(fixture.reference, in: fixture.reader)
        let (first, second) = try await (hovered, opened)
        XCTAssertEqual(first.body, "Original")
        XCTAssertEqual(second.body, first.body)
        XCTAssertEqual(first.changedFiles, 1)
        XCTAssertNotNil(first.baseOID)
        XCTAssertNotNil(first.createdAt)
        XCTAssertNotNil(first.updatedAt)

        try fixture.configure("detailsPanel", ["title": "After refresh", "body": "Updated"])
        let revisited = try await panel.read(fixture.reference, in: fixture.reader)
        XCTAssertEqual(revisited.body, first.body)
        XCTAssertNil(panel.cachedDetails(fixture.reference, in: GitHubReader(directory: "/")))
        let refreshed = try await panel.read(fixture.reference, in: fixture.reader, refresh: true)
        XCTAssertEqual(refreshed.body, "Updated")
        let requests = try String(contentsOf: fixture.file.appendingPathExtension("reads"), encoding: .utf8)
        XCTAssertEqual(requests.split(separator: "\n"), ["detail", "detail"])
    }

    func testReviewDraftSurvivesReopeningAndIsIsolatedByPullRequest() throws {
        let fixture = try ThreadGitHubFixture()
        let workspace = fixture.open()
        defer { workspace.terminate() }
        let scope = try XCTUnwrap(workspace.gitHubScope)
        let first = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/workspace/pull/42"))
        let other = try XCTUnwrap(GitHubPullRequestReference(url: "https://github.com/fixture/other/pull/42"))
        let opened = workspace.pullRequestPanels.session(for: first, in: scope)
        opened.draft.body = "Check the boundary case"
        opened.draft.comments = [.init(id: UUID(), headOID: "abcd", path: "README.md", line: 2, side: .right, body: "Explain this")]
        opened.openFile("README.md", line: 2, side: .right)
        XCTAssertEqual(workspace.pullRequestPanels.session(for: first, in: scope).tab, .code)
        XCTAssertTrue(workspace.pullRequestPanels.session(for: other, in: scope).draft.comments.isEmpty)
        let restored = PullRequestPanelSessions(root: workspace.root).session(for: first, in: scope).draft
        XCTAssertEqual(restored.body, opened.draft.body)
        XCTAssertEqual(restored.comments, opened.draft.comments)
        restored.body = ""
        restored.comments = []
        XCTAssertNil(restored.storageError)
        XCTAssertTrue(PullRequestPanelSessions(root: workspace.root).session(for: first, in: scope).draft.body.isEmpty)
    }
}

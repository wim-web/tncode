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

    func testPullRequestLinksChooseTheDetailOrKeepTheirWebDestination() throws {
        func tab(_ address: String) throws -> WorkspacePanelTab? {
            WorkspacePanelTab(pullRequestURL: try XCTUnwrap(URL(string: address)))
        }
        let base = "https://github.com/Team/App/pull/42"
        let reference = try XCTUnwrap(GitHubPullRequestReference(url: base))
        XCTAssertEqual(try tab(base), .pullRequest(reference))
        XCTAssertEqual(try tab(base + "/"), .pullRequest(reference))
        for suffix in ["/files", "/commits/abc", "/checks?check_run_id=17", "#issuecomment-123", "?w=1"] {
            XCTAssertEqual(try tab(base + suffix), .browser, suffix)
        }
        for url in ["https://github.com/Team/App/issues/42", "https://github.com/Team/App/pull/0",
                    "https://github.com/Team/App/pull/42extra", "https://github.com.example.org/Team/App/pull/42",
                    "https://user@github.com/Team/App/pull/42"] {
            XCTAssertNil(try tab(url), url)
        }
    }
}

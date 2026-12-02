import SwiftUI
import XCTest
@testable import tncode

@MainActor
final class PullRequestNavigationTests: XCTestCase {
    func testTranscriptOpensPullRequestInWorkspaceAndPassesOrdinaryLinksThrough() throws {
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
    }
}

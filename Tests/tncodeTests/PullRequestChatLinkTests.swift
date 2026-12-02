import AppKit
import XCTest
@testable import tncode

@MainActor
final class PullRequestChatLinkTests: XCTestCase {
    private let url = URL(string: "https://github.com/fixture/workspace/pull/42/files#diff-example")!

    func testComposerMentionAndRawURLKeepTheirTextAndUTF16Ranges() throws {
        let mention = ComposerPullRequest(number: 42, title: "Fix [paths] \\ on macOS", url: url,
                                          state: "OPEN", isDraft: false).mention
        let text = "👩🏽‍💻 \(mention) and (\(url.absoluteString))."
        let matches = PullRequestChatLink.matches(in: text)
        XCTAssertEqual(matches.map(\.link.url), [url, url])
        XCTAssertEqual(matches.map { (text as NSString).substring(with: $0.range) }, [mention, url.absoluteString])
        XCTAssertEqual(matches.first?.range.location, "👩🏽‍💻 ".utf16.count)

        let attributed = NSMutableAttributedString(string: text)
        PullRequestChatLink.addMissingLinks(to: attributed)
        XCTAssertEqual(attributed.string, text)
        for match in matches {
            XCTAssertEqual(attributed.attribute(.link, at: match.range.location, effectiveRange: nil) as? URL, url)
        }
    }

    func testMarkdownLabelKeepsItsDestinationAndCodeStaysPlain() throws {
        let external = URL(string: "https://example.org")!
        let source = "[Review changes](\(url)) `\(url)` [\(url)](\(external)) \(url)"
        let attributed = NSMutableAttributedString(attributedString: NSAttributedString(ChatMarkdownBlock.inline(source)))
        let text = attributed.string as NSString
        PullRequestChatLink.addMissingLinks(to: attributed)
        XCTAssertEqual(attributed.attribute(.link, at: text.range(of: "Review changes").location, effectiveRange: nil) as? URL, url)
        XCTAssertNil(attributed.attribute(.link, at: text.range(of: url.absoluteString).location, effectiveRange: nil))
        let start = NSMaxRange(text.range(of: url.absoluteString))
        let middle = text.range(of: url.absoluteString, options: [], range: NSRange(location: start, length: text.length - start))
        XCTAssertNotEqual(middle.location, NSNotFound)
        if middle.location != NSNotFound {
            XCTAssertEqual(attributed.attribute(.link, at: middle.location, effectiveRange: nil) as? URL, external)
        }
        XCTAssertEqual(attributed.attribute(.link, at: text.range(of: url.absoluteString, options: .backwards).location,
                                            effectiveRange: nil) as? URL, url)
    }

    func testDetectionLeavesOtherLinksAndBareNumbersAlone() {
        let text = """
        #42 https://github.com/fixture/workspace/issues/42 https://github.com.example/fixture/workspace/pull/42
        https://github.com/fixture/workspace/pull/42abc https://github.com/fixture/workspace/pull/0
        https://example.org/?target=https://github.com/fixture/workspace/pull/42
        """
        XCTAssertTrue(PullRequestChatLink.matches(in: text).isEmpty)
    }

    func testModifierRoutingKeepsEditingAndContextMenuGesturesAvailable() {
        XCTAssertEqual(PullRequestChatLink.destination(editing: false, modifiers: []), .workspace)
        XCTAssertEqual(PullRequestChatLink.destination(editing: false, modifiers: .command), .external)
        XCTAssertNil(PullRequestChatLink.destination(editing: false, modifiers: .control))
        XCTAssertNil(PullRequestChatLink.destination(editing: false, modifiers: .shift))
        XCTAssertNil(PullRequestChatLink.destination(editing: true, modifiers: []))
        XCTAssertNil(PullRequestChatLink.destination(editing: true, modifiers: [.command, .shift]))
        XCTAssertEqual(PullRequestChatLink.destination(editing: true, modifiers: .option), .workspace)
        XCTAssertEqual(PullRequestChatLink.destination(editing: true, modifiers: .command), .external)
        XCTAssertEqual(PullRequestChatLink.destination(editing: true, modifiers: [.command, .option]), .external)
    }

    func testNativeMenuInvokesInjectedHandlersWithOriginalURL() throws {
        let app = NSApplication.shared
        var opened: URL?
        var external: URL?
        var copied: URL?
        let actions = PullRequestLinkActions(openWorkspace: { opened = $0 }, openExternal: { external = $0 },
                                             copy: { copied = $0 }, preview: { _ in XCTFail("Menu should not read a preview"); return nil })
        let view = MenuView()
        view.actions = actions
        let menu = NSMenu()
        let nativeItem = menu.addItem(withTitle: "Copy", action: nil, keyEquivalent: "")
        _ = view.addPullRequestMenu(to: menu, for: try XCTUnwrap(PullRequestChatLink(url)))
        XCTAssertTrue(menu.items.first === nativeItem)
        for item in menu.items.dropFirst(2) {
            XCTAssertTrue(app.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        XCTAssertEqual(opened, url)
        XCTAssertEqual(external, url)
        XCTAssertEqual(copied, url)
    }

    func testHoverWaitsForIntentAndDoesNotShowCancelledResponses() async throws {
        let link = try XCTUnwrap(PullRequestChatLink(url))
        let result = try JSONDecoder().decode(GitHubPullRequestPreview.self, from: Data("""
        {"number":42,"title":"Fix paths","state":"OPEN","isDraft":false,"author":null,
         "url":"\(url)","createdAt":"2026-11-01T12:00:00Z"}
        """.utf8))
        var requested: [GitHubPullRequestReference] = []
        var shown: [String] = []
        let actions = PullRequestLinkActions(openWorkspace: { _ in }, openExternal: { _ in }, copy: { _ in }, preview: { reference in
            requested.append(reference)
            return result
        })
        let intent = PullRequestHoverIntent()
        let cancelled = intent.begin(link, actions: actions, delay: .seconds(60)) { shown.append($0.pullRequest.title) }
        intent.cancel()
        await cancelled.value
        XCTAssertTrue(requested.isEmpty)
        XCTAssertTrue(shown.isEmpty)

        let completed = intent.begin(link, actions: actions, delay: .zero) { shown.append($0.pullRequest.title) }
        await completed.value
        XCTAssertEqual(requested, [link.reference])
        XCTAssertEqual(shown, ["Fix paths"])

        let revoked = PullRequestLinkActions(openWorkspace: { _ in }, openExternal: { _ in }, copy: { _ in }, preview: { _ in
            intent.cancel()
            return result
        })
        let stale = intent.begin(link, actions: revoked, delay: .zero) { shown.append($0.pullRequest.title) }
        await stale.value
        XCTAssertEqual(shown, ["Fix paths"])
    }

    func testPreviewChecksRepositoryBeforeReadingAndValidatesResponse() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try git("init", "--quiet", in: root)
        try git("remote", "add", "origin", "https://github.com/fixture/workspace.git", in: root)
        let log = root.appendingPathComponent("commands")
        let state = root.appendingPathComponent("state")
        try "initial".write(to: state, atomically: true, encoding: .utf8)
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let fixture = package.appendingPathComponent("scripts/fixtures/github-read")
        let reader = GitHubReader(directory: root.path, environment: [
            "PATH": fixture.path + ":/usr/bin:/bin", "HOME": root.path,
            "PI_GH_FIXTURE_LOG": log.path, "PI_GH_FIXTURE_STATE": state.path
        ])
        let link = try XCTUnwrap(PullRequestChatLink(url))
        let preview = try await reader.pullRequestPreview(for: link.reference)
        XCTAssertEqual(preview.pullRequest.title, "Update checkout")
        XCTAssertEqual(preview.pullRequest.author?.login, "fixture-author")
        XCTAssertTrue(preview.pullRequest.isDraft)
        XCTAssertEqual(preview.url, link.reference.url.absoluteString)
        let firstRead = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(firstRead.contains("pr view 42 --json number,title,state,isDraft,author,url,createdAt --repo github.com/fixture/workspace"))

        try git("remote", "set-url", "origin", "https://github.com/fixture/unrelated.git", in: root)
        do {
            _ = try await reader.pullRequestPreview(for: link.reference)
            XCTFail("An unrelated checkout must not preview this link")
        } catch GitHubReader.ReadError.repositoryChanged {}
        XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), firstRead)

        try git("remote", "set-url", "origin", "https://github.com/fixture/workspace.git", in: root)
        try "wrong-repo".write(to: state, atomically: true, encoding: .utf8)
        do {
            _ = try await reader.pullRequestPreview(for: link.reference)
            XCTFail("A response for another repository must not be shown")
        } catch GitHubReader.ReadError.invalidResponse(.pullRequests) {}
    }

    private func git(_ arguments: String..., in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = directory
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    private final class MenuView: PullRequestLinkTextView {
        var actions: PullRequestLinkActions?
        override var pullRequestActions: PullRequestLinkActions? { actions }
    }
}

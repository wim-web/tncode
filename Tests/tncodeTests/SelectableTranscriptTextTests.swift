import AppKit
import SwiftUI
import XCTest
@testable import tncode

@MainActor
final class SelectableTranscriptTextTests: XCTestCase {
    func testUpdatingSelectionAddressLeavesTypesetTextIntact() throws {
        _ = NSApplication.shared
        let url = try XCTUnwrap(URL(string: "https://github.com/fixture/workspace/pull/42"))
        let text = ChatMarkdownBlock.inline("**返信** 👩🏽‍💻 \(url.absoluteString)")
        let owner = TranscriptSelectionController()
        func row(_ index: Int) -> some View {
            SelectableTranscriptText(text, color: .primary, line: 2, cell: 3)
                .environment(\.transcriptSelectionRow, .init(owner: owner, index: index))
                .environment(\.transcriptBlock, 1)
        }
        let host = NSHostingView(rootView: row(0))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(textRun(in: host))
        let storage = try XCTUnwrap(view.textStorage)
        let linkRange = (storage.string as NSString).range(of: url.absoluteString)
        XCTAssertNotEqual(linkRange.location, NSNotFound)
        XCTAssertEqual(storage.attribute(.link, at: linkRange.location, effectiveRange: nil) as? URL, url)
        let observer = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                                              object: storage, queue: nil) { _ in
            XCTFail("Moving the selection address rewrote the transcript text")
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        host.rootView = row(1)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.start, .init(row: 1, block: 1, line: 2, cell: 3))
        XCTAssertTrue(view.owner === owner)
    }

    func testAttributeAndAppearanceChangesRefreshIdenticalCharacters() throws {
        _ = NSApplication.shared
        let url = try XCTUnwrap(URL(string: "https://example.org"))
        var linked = AttributedString("link")
        linked.link = url
        func row(_ text: AttributedString, _ scheme: ColorScheme, _ size: Int) -> some View {
            SelectableTranscriptText(text, color: .black)
                .environment(\.colorScheme, scheme)
                .environment(\.t3Typography, T3Typography(interfaceSize: size))
        }
        let host = NSHostingView(rootView: row(AttributedString("link"), .light, 16))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
        host.layoutSubtreeIfNeeded()
        let storage = try XCTUnwrap(textRun(in: host)?.textStorage)
        XCTAssertNil(storage.attribute(.link, at: 0, effectiveRange: nil))
        host.rootView = row(linked, .light, 16)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(storage.attribute(.link, at: 0, effectiveRange: nil) as? URL, url)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, NSColor(T3Palette.light.link))
        host.rootView = row(linked, .dark, 16)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, NSColor(T3Palette.dark.link))
        host.rootView = row(linked, .dark, 20)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual((storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize,
                       T3Typography(interfaceSize: 20).interfaceNSFont(size: T3Type.body).pointSize)
    }

    func testHighlightedCodeKeepsItsTokenColoursUnderTheTextColour() throws {
        _ = NSApplication.shared
        let source = "let limit = 5 // café"
        let colors = PullRequestMarkdownSyntax.Colors(T3Palette(.dark))
        let code = PullRequestMarkdownSyntax.highlight(source, language: "swift", colors: colors)
        let host = NSHostingView(rootView: SelectableTranscriptText(code, color: .white, code: true))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
        host.layoutSubtreeIfNeeded()
        let storage = try XCTUnwrap(textRun(in: host)?.textStorage)
        XCTAssertEqual(storage.string, source)
        func color(of token: String) -> NSColor? {
            storage.attribute(.foregroundColor, at: (source as NSString).range(of: token).location, effectiveRange: nil) as? NSColor
        }
        XCTAssertEqual(color(of: "let"), NSColor(colors.keyword))
        XCTAssertEqual(color(of: "5"), NSColor(colors.literal))
        XCTAssertEqual(color(of: "// café"), NSColor(colors.comment))
        XCTAssertEqual(color(of: " = "), NSColor(Color.white))
    }

    func testReplacementWithDecomposedTextUpdatesSelectionOffsets() throws {
        _ = NSApplication.shared
        func row(_ characters: String, line: Int) -> SelectableTranscriptText {
            SelectableTranscriptText(AttributedString(characters), color: .primary, line: line)
        }
        let host = NSHostingView(rootView: row("é", line: 0))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 60)
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(textRun(in: host))
        XCTAssertEqual(view.string.utf16.count, 1)
        host.rootView = row("e\u{0301}", line: 1)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.string.utf16.count, 2)
    }

    private func textRun(in view: NSView) -> TranscriptRunView? {
        if let run = view as? TranscriptRunView { return run }
        return view.subviews.lazy.compactMap { self.textRun(in: $0) }.first
    }
}

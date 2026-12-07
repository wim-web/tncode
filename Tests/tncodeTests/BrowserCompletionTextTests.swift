import XCTest
@testable import tncode

final class BrowserCompletionTextTests: XCTestCase {
    func testAssistantHistoryShowsBrowserTitlesAlongsideFormattedReply() {
        let text = """
        途中経過

        ::browser-complete{title="再現した Muse 取得エラー"}

        ::browser-complete{title="Verified Muse quota import"}

        **結果**を確認しました。
        """
        let rendered = TranscriptText.rendered(text, role: .assistant)
        XCTAssertEqual(String(rendered.characters), "途中経過\n\n再現した Muse 取得エラー\n\nVerified Muse quota import\n\n結果を確認しました。")
        XCTAssertTrue(rendered.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertEqual(String(TranscriptText.rendered(text, role: .user).characters), text)
    }

    func testCopyAndRenderingPreserveMarkdownAndLiteralDirectiveExamples() {
        let marker = #"::browser-complete{title="Verified Muse"}"#
        let examples = """
        ## Notes

        > \(marker)

        ~~~~text
        ~~~
        \(marker)
        ~~~~

            \(marker)

        The example is `\(marker)`.

        A multiline `literal
        \(marker)
        ends here`.

        \(marker) has trailing prose.

        ::browser-complete{title=invalid}
        """
        let source = examples + "\r\n\r\n" + #"::browser-complete{title="Checked \"Muse\""}"# + "\r\n"
        let display = TranscriptText.displaySource(source, role: .assistant)
        XCTAssertEqual(display, examples + "\r\n\r\nChecked \"Muse\"\r\n")
        XCTAssertEqual(ChatMarkdownBlock.parse(display).last, .paragraph(#"Checked "Muse""#))
        XCTAssertEqual(TranscriptText.displaySource(source, role: .user), source)
    }

    func testTitlePunctuationIsVerbatimInDisplaySearchAndCopy() {
        let title = "## [Muse](https://example.com) `quota` **import**"
        let directive = "::browser-complete{title=\"\(title)\"}"
        let source = TranscriptText.displaySource(directive, role: .assistant, format: .markdownBlocks)
        guard case .paragraph? = ChatMarkdownBlock.parse(source).first else {
            return XCTFail("A browser headline must be a paragraph")
        }
        let rendered = TranscriptText.rendered(directive, role: .assistant)
        XCTAssertEqual(String(rendered.characters), title)
        XCTAssertTrue(rendered.runs.allSatisfy { $0.link == nil && $0.inlinePresentationIntent == nil })
        XCTAssertEqual(TranscriptText.displaySource(directive, role: .assistant), title)
    }
}

import Foundation
import XCTest
@testable import tncode

final class PullRequestMarkdownTests: XCTestCase {
    private let url = URL(string: "https://github.com/fixture/workspace/pull/21")!

    func testGitHubMarkdownKeepsStructureAndFormatting() throws {
        let blocks = PullRequestMarkdownBlock.parse("""
        Overview
        ========

        **bold** *emphasis* ~~strike~~ and `#13`
        next line

        - [ ] One
          - [x] **Nested**
        - Three

        3. Third
        4. Fourth

        Name | Value
        --- | ---:
        a \\| b | `5`
        empty |

        ```swift
        let text = "<script>#13</script>"
        ```

        > Quoted [link](https://example.com/)

        ---

        After the rule
        """, baseURL: url)

        guard case .heading(1, let title) = blocks.first?.kind else { return XCTFail("Missing heading") }
        XCTAssertEqual(String(title.characters), "Overview")
        let paragraphs = blocks.compactMap { block -> AttributedString? in
            if case .paragraph(let text) = block.kind { return text }
            return nil
        }
        let formatted = try XCTUnwrap(paragraphs.first)
        XCTAssertEqual(String(formatted.characters), "bold emphasis strike and #13\nnext line")
        XCTAssertTrue(formatted.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(formatted.runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true })
        XCTAssertTrue(formatted.runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true })
        let inlineCode = try XCTUnwrap(formatted.runs.first { $0.inlinePresentationIntent?.contains(.code) == true })
        XCTAssertEqual(String(formatted[inlineCode.range].characters), "#13")
        XCTAssertNil(inlineCode.link)
        XCTAssertEqual(blocks.compactMap(\.marker), ["☐", "☑", "•", "3.", "4."])
        XCTAssertEqual(blocks.first { $0.marker == "☑" }?.listDepth, 1)
        XCTAssertEqual(blocks.first { $0.quoteDepth > 0 }?.quoteDepth, 1)

        let table = try XCTUnwrap(blocks.first { if case .table = $0.kind { true } else { false } })
        guard case .table(let columns, let rows) = table.kind else { return XCTFail("Missing table") }
        XCTAssertEqual(columns, [.left, .right])
        XCTAssertEqual(rows.map(\.isHeader), [true, false, false])
        XCTAssertEqual(rows[1].cells[0].map { String($0.characters) }, "a | b")
        XCTAssertEqual(rows[1].cells[1].map { String($0.characters) }, "5")

        let code = try XCTUnwrap(blocks.first { if case .code = $0.kind { true } else { false } })
        guard case .code(let language, let source) = code.kind else { return XCTFail("Missing code block") }
        XCTAssertEqual(language, "swift")
        XCTAssertEqual(source, #"let text = "<script>#13</script>""#)
        XCTAssertTrue(blocks.contains { if case .rule = $0.kind { true } else { false } })
    }

    func testLinksAndImagesContainOnlySafeDestinations() throws {
        let blocks = PullRequestMarkdownBlock.parse("""
        See #17, another/project#28, [fragment](#discussion_r1), [file](./docs/guide.md), [root](/fixture/workspace/pull/5).
        [ref][spec] and https://example.org/hello.
        [script](javascript:alert%281%29) [local](file:///etc/passwd)
        ![Screenshot](https://example.org/screen.png) ![](https://example.org/b.png)
        <img src="https://untrusted.example/a" onerror="alert(1)">

        [spec]: https://example.org/spec
        """, baseURL: url)
        var text = AttributedString()
        for block in blocks {
            if case .paragraph(let content) = block.kind { text += content }
        }
        let links = Dictionary(uniqueKeysWithValues: text.runs.compactMap { run -> (String, String)? in
            guard let link = run.link else { return nil }
            return (String(text[run.range].characters), link.absoluteString)
        })
        XCTAssertEqual(links["#17"], "https://github.com/fixture/workspace/issues/17")
        XCTAssertEqual(links["another/project#28"], "https://github.com/another/project/issues/28")
        XCTAssertEqual(links["fragment"], "https://github.com/fixture/workspace/pull/21#discussion_r1")
        XCTAssertEqual(links["file"], "https://github.com/fixture/workspace/blob/HEAD/docs/guide.md")
        XCTAssertEqual(links["root"], "https://github.com/fixture/workspace/pull/5")
        XCTAssertEqual(links["ref"], "https://example.org/spec")
        XCTAssertEqual(links["https://example.org/hello"], "https://example.org/hello")
        XCTAssertEqual(links["▧ Screenshot"], "https://example.org/screen.png")
        XCTAssertEqual(links["Image"], "https://example.org/b.png")
        XCTAssertNil(links["script"])
        XCTAssertNil(links["local"])
        XCTAssertFalse(String(text.characters).contains("onerror"))
        XCTAssertFalse(text.runs.contains { $0.imageURL != nil })
    }
}

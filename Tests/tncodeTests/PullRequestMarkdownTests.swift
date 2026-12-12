import Foundation
import SwiftUI
import XCTest
@testable import tncode

final class PullRequestMarkdownTests: XCTestCase {
    private let url = URL(string: "https://github.com/fixture/workspace/pull/21")!

    @MainActor
    func testSelectionSpansParagraphsHeadingsAndListItems() throws {
        _ = NSApplication.shared
        let markdown = PullRequestMarkdown(text: """
        ## Why

        スクリーンショットを比較します。

        ## What changed

        - `show_widget` を追加
        - [説明](https://example.com/)を更新

        ## Scope

        ツールのみ

        ## Verification

        - テストが通りました。
        """, baseURL: url)
        let host = NSHostingView(rootView: markdown)
        host.frame = NSRect(x: 0, y: 0, width: 480, height: 640)
        host.layoutSubtreeIfNeeded()

        let view = try XCTUnwrap(selectableText(in: host, containing: "リーンショット"))
        let text = view.string as NSString
        let start = text.range(of: "リーンショット")
        let end = text.range(of: "テストが通り")
        guard end.location != NSNotFound else { return XCTFail("Selection stopped at \(text)") }
        view.setSelectedRange(NSUnionRange(start, end))
        XCTAssertEqual(view.selectedRange(), NSUnionRange(start, end))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(view.writeSelection(to: board, types: view.writablePasteboardTypes))
        let copied = try XCTUnwrap(board.string(forType: .string))
        XCTAssertEqual(copied.replacingOccurrences(of: "\t", with: " ").components(separatedBy: "\n"), [
            "リーンショットを比較します。", "What changed", "• show_widget を追加", "• 説明を更新",
            "Scope", "ツールのみ", "Verification", "• テストが通り"
        ])
    }

    @MainActor
    func testLinkInSelectableListOpensInWorkspace() throws {
        _ = NSApplication.shared
        var opened: URL?
        let markdown = PullRequestMarkdown(text: "変更点\n\n1. [詳細](https://example.com/)を確認", baseURL: url)
            .environment(\.openWorkspaceContentLink, { opened = $0 })
        let host = NSHostingView(rootView: markdown)
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        host.layoutSubtreeIfNeeded()

        let view = try XCTUnwrap(selectableText(in: host, containing: "変更点"))
        let label = try XCTUnwrap(view.string.range(of: "詳細"))
        let index = NSRange(label, in: view.string).location
        let link = try XCTUnwrap(view.textStorage?.attribute(.link, at: index, effectiveRange: nil) as? URL)
        XCTAssertEqual(view.delegate?.textView?(view, clickedOnLink: link, at: index), true)
        XCTAssertEqual(opened, URL(string: "https://example.com/"))
    }

    @MainActor
    private func selectableText(in view: NSView, containing string: String) -> NSTextView? {
        if let text = view as? NSTextView, text.isSelectable, text.string.contains(string) { return text }
        return view.subviews.lazy.compactMap { self.selectableText(in: $0, containing: string) }.first
    }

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

    func testFenceHighlightPreservesTextAndFallsBackForUnknownOrLargeFences() {
        let source = ##"let retryLimit = 5 // café"##
        for palette in [T3Palette(.light), T3Palette(.dark)] {
            let colors = PullRequestMarkdownSyntax.Colors(palette)
            let styled = PullRequestMarkdownSyntax.highlight(source, language: "Swift", colors: colors)
            XCTAssertEqual(String(styled.characters), source)
            XCTAssertEqual(styled.runs.filter { $0.foregroundColor == colors.keyword }.map {
                String(styled[$0.range].characters)
            }, ["let"])
            XCTAssertEqual(styled.runs.filter { $0.foregroundColor == colors.comment }.map {
                String(styled[$0.range].characters)
            }, ["// café"])
            XCTAssertEqual(PullRequestMarkdownSyntax.highlight(source, language: "text", colors: colors),
                           AttributedString(source))
        }
        let generated = String(repeating: "let retryLimit = 5\n", count: 2_000)
        XCTAssertEqual(PullRequestMarkdownSyntax.highlight(generated, language: "swift", colors: .init(T3Palette(.light))),
                       AttributedString(generated))
    }

    func testFenceHighlightReadsTheInfoStringAndColoursDiffsSQLAndShell() {
        let colors = PullRequestMarkdownSyntax.Colors(T3Palette(.dark))
        func runs(_ text: AttributedString, _ color: Color) -> [String] {
            text.runs.filter { $0.foregroundColor == color }.map { String(text[$0.range].characters) }
        }
        // The language is the info string's first word, whatever follows it.
        let titled = PullRequestMarkdownSyntax.highlight("let a = 1", language: #"swift title="Foo.swift""#, colors: colors)
        XCTAssertEqual(runs(titled, colors.keyword), ["let"])
        XCTAssertEqual(PullRequestMarkdownSyntax.languageName("TS {1,3}"), "ts")
        XCTAssertNil(PullRequestMarkdownSyntax.languageName("  "))

        let diff = "diff --git a/a.swift b/a.swift\n--- a/a.swift\n+++ b/a.swift\n@@ -1,2 +1,2 @@\n let a = 1\n-let b = 2\n+let b = 3"
        let patch = PullRequestMarkdownSyntax.highlight(diff, language: "diff", colors: colors)
        XCTAssertEqual(String(patch.characters), diff)
        XCTAssertEqual(runs(patch, colors.added), ["+let b = 3"])
        XCTAssertEqual(runs(patch, colors.removed), ["-let b = 2\n"])
        XCTAssertEqual(runs(patch, colors.literal), ["@@ -1,2 +1,2 @@\n"])
        XCTAssertEqual(runs(patch, colors.comment).joined(), "diff --git a/a.swift b/a.swift\n--- a/a.swift\n+++ b/a.swift\n")

        let query = "SELECT name FROM users -- everyone\nwhere id = 7"
        let sql = PullRequestMarkdownSyntax.highlight(query, language: "sql", colors: colors)
        XCTAssertEqual(String(sql.characters), query)
        XCTAssertEqual(runs(sql, colors.keyword), ["SELECT", "FROM", "where"])
        XCTAssertEqual(runs(sql, colors.comment), ["-- everyone"])

        let shell = PullRequestMarkdownSyntax.highlight("# build\nif swift build; then echo \"ok\"; fi", language: "zsh", colors: colors)
        XCTAssertEqual(runs(shell, colors.comment), ["# build"])
        XCTAssertEqual(runs(shell, colors.keyword), ["if", "then", "fi"])
        XCTAssertEqual(runs(shell, colors.literal), ["\"ok\""])
    }

    func testLinksAndImagesContainOnlySafeDestinations() throws {
        let blocks = PullRequestMarkdownBlock.parse("""
        See #17, another/project#28, [fragment](#discussion_r1), [file](./docs/guide.md), [root](/fixture/workspace/pull/5).
        [ref][spec] and https://example.org/hello.
        [script](javascript:alert%281%29) [local](file:///etc/passwd)
        ![Screenshot](https://example.org/screen.png) ![](https://example.org/b.png)
        <img src="https://untrusted.example/a" alt="HTML image" onerror="alert(1)">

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
        XCTAssertEqual(links["Screenshot"], "https://example.org/screen.png")
        XCTAssertEqual(links["Image"], "https://example.org/b.png")
        XCTAssertEqual(links["HTML image"], "https://untrusted.example/a")
        XCTAssertNil(links["script"])
        XCTAssertNil(links["local"])
        XCTAssertFalse(String(text.characters).contains("onerror"))
        XCTAssertEqual(text.runs.compactMap { $0.imageURL?.absoluteString }, [
            "https://example.org/screen.png", "https://example.org/b.png", "https://untrusted.example/a"
        ])
    }

    func testImagesUseVerifiedHeadRepositoryAndLeaveUnsafeDestinationsAsAltText() throws {
        let fork = try XCTUnwrap(GitHubRepository(owner: "source", name: "fork"))
        let head = String(repeating: "abcd", count: 10)
        let revision = try XCTUnwrap(PullRequestMarkdownRevision(repository: fork, commit: head))
        let blocks = PullRequestMarkdownBlock.parse("""
        Ship ![logo](./doc/../my%20logo.png) today
        [![badge](https://images.example/badge.png)](https://example.org/build)

        ![private screenshot](/user-attachments/assets/abc)

        ![escape](../../other.png) ![disk](file:///tmp/a.png) ![auth](https://a:b@images.example/a.png)

        https://images.example/standalone.jpg

        <img src="https://images.example/hidden.png" onerror="run()">

        `![code](https://images.example/hidden.png)`
        """, baseURL: url, revision: revision)
        let images = blocks.flatMap { block -> [(String, String, String?)] in
            guard case .paragraph(let text) = block.kind else { return [] }
            return text.runs.compactMap { run in
                guard let image = run.imageURL else { return nil }
                return (String(text[run.range].characters), image.absoluteString, run.link?.absoluteString)
            }
        }
        XCTAssertEqual(images.map(\.0), ["logo", "badge", "private screenshot", "https://images.example/standalone.jpg", "Image"])
        XCTAssertEqual(images.map(\.1), [
            "https://raw.githubusercontent.com/source/fork/\(head)/my%20logo.png",
            "https://images.example/badge.png",
            "https://github.com/user-attachments/assets/abc",
            "https://images.example/standalone.jpg",
            "https://images.example/hidden.png"
        ])
        XCTAssertEqual(images[1].2, "https://example.org/build")
        XCTAssertTrue(paragraphs(blocks).contains("escape disk auth"))
        XCTAssertTrue(paragraphs(blocks).contains("![code](https://images.example/hidden.png)"))

        let unverified = PullRequestMarkdownBlock.parse("![Alt](image.png)", baseURL: url)
        guard case .paragraph(let alt) = unverified.first?.kind else { return XCTFail("Missing alt text") }
        XCTAssertEqual(String(alt.characters), "Alt")
        XCTAssertNil(alt.runs.first?.imageURL)
        XCTAssertNil(alt.runs.first?.link)
        XCTAssertNil(PullRequestMarkdownRevision(repository: fork, commit: "unverified"))
    }

    func testGitHubImageLinkUsesRawBytesAndOpensTheOriginalPage() throws {
        let blocks = PullRequestMarkdownBlock.parse("""
        Before
        ![diagram](https://github.com/source/fork/blob/main/art.png)
        After
        """, baseURL: url)
        XCTAssertEqual(paragraphs(blocks), ["Before", "diagram", "After"])
        guard case .paragraph(let image) = blocks.dropFirst().first?.kind
        else { return XCTFail("Missing image on its own line") }
        XCTAssertEqual(image.runs.first?.imageURL?.absoluteString, "https://raw.githubusercontent.com/source/fork/main/art.png")
        XCTAssertEqual(image.runs.first?.link?.absoluteString, "https://github.com/source/fork/blob/main/art.png")
    }

    func testImageCredentialsAreScopedToGitHubAndRemovedOnRedirect() throws {
        let raw = try XCTUnwrap(URL(string: "https://raw.githubusercontent.com/source/fork/main/art.png"))
        let other = try XCTUnwrap(URL(string: "https://raw.githubusercontent.com.example.test/art.png"))
        let plain = try XCTUnwrap(URL(string: "http://raw.githubusercontent.com/source/fork/main/art.png"))
        let file = try XCTUnwrap(URL(string: "file:///tmp/art.png"))
        let port = try XCTUnwrap(URL(string: "https://raw.githubusercontent.com:8443/source/fork/main/art.png"))
        XCTAssertEqual(PullRequestMarkdownMedia.request(for: raw, token: "fixture")?.value(forHTTPHeaderField: "Authorization"),
                       "Bearer fixture")
        for untrusted in [other, plain, port] {
            let request = try XCTUnwrap(PullRequestMarkdownMedia.request(for: untrusted, token: "fixture"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        }
        let redirect = try XCTUnwrap(PullRequestMarkdownMedia.redirect(to: other, from: raw))
        XCTAssertEqual(redirect.url, other)
        XCTAssertNil(redirect.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(PullRequestMarkdownMedia.redirect(to: plain, from: raw))
        XCTAssertNil(PullRequestMarkdownMedia.redirect(to: file, from: raw))
    }

    func testImageDecoderMakesAnImageAndRejectsHTML() throws {
        let png = try XCTUnwrap(Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII="))
        let image = try XCTUnwrap(PullRequestMarkdownImage.decode(png))
        XCTAssertEqual(image.width, 1)
        XCTAssertEqual(image.height, 1)
        XCTAssertNil(PullRequestMarkdownImage.decode(Data("<img src=file:///tmp/image.png>".utf8)))
    }

    func testCheckboxEditsOnlyTheExactParsedMarkerInTheCurrentSource() throws {
        let body = """
        🧪 decomposed e\u{301}

        1. [ ] Duplicate
           - [X] Duplicate
           - \\[ ] Escaped
           - &#91; ] Entity
           - `[ ]` Inline code

        > - [ ] Quoted

        ```md
        - [ ] Fenced
        ```

            - [ ] Indented

        <!--
        - [ ] Hidden
        -->

        -\t[ ] Tab
        """.replacingOccurrences(of: "\n", with: "\r\n")
        let tasks = PullRequestMarkdownBlock.parse(body, baseURL: url).compactMap(\.task)
        XCTAssertEqual(tasks.map(\.isChecked), [false, true, false, false])
        let nested = try XCTUnwrap(tasks.dropFirst().first)
        let expected = body.replacingOccurrences(of: "- [X] Duplicate", with: "- [ ] Duplicate")
        let updated = try XCTUnwrap(nested.settingChecked(false, in: body, expected: body))
        XCTAssertEqual(Array(updated.utf8), Array(expected.utf8))
        XCTAssertNil(nested.settingChecked(false, in: updated, expected: body))
        XCTAssertNil(nested.settingChecked(false, in: body.precomposedStringWithCanonicalMapping, expected: body))
        XCTAssertNil(nested.settingChecked(true, in: body, expected: body))

        let tab = try XCTUnwrap(tasks.last)
        XCTAssertEqual(tab.settingChecked(true, in: body, expected: body),
                       body.replacingOccurrences(of: "-\t[ ] Tab", with: "-\t[x] Tab"))
    }

    func testGitHubAlertsRecognizeAllVariantsAndPreserveQuotedBody() {
        let body = """
        > [!NOTE]
        > **Emphasis** first.

        > [!tip]
        >
        > Next paragraph.

        > [!IMPORTANT]

        > [!WARNING]
        > Guard.

        > [!CAUTION]
        > Stop.

        > [!NOTE] same line

        > `[!TIP]`

        ```md
        > [!CAUTION]
        ```
        """
        let blocks = PullRequestMarkdownBlock.parse(body, baseURL: url)
        let variants = blocks.compactMap { block -> PullRequestMarkdownAlert? in
            if case .alert(let variant) = block.kind { return variant }
            return nil
        }
        XCTAssertEqual(variants, [.note, .tip, .important, .warning, .caution])
        XCTAssertEqual(paragraphs(blocks), ["Emphasis first.", "Next paragraph.", "Guard.", "Stop.", "[!NOTE] same line", "[!TIP]"])
    }

    func testDetailsNestAndKeepBodyAndFollowingMarkdownInOrder() throws {
        let body = """
        Before

        <details open>
        <summary>🧪 **Results**</summary>

        - [ ] Review

        <details><summary>Inner &amp; more</summary>Nested</details>

        ```html
        </details>
        ```

        <!-- <details><summary>Hidden</summary>Secret</details> -->
        </details>

        ---

        ![](https://images.example/after.png)
        """
        let blocks = PullRequestMarkdownBlock.parse(body, baseURL: url)
        XCTAssertEqual(blocks.count, 4)
        guard case .disclosure(let detail, let summary, let children) = blocks.dropFirst().first?.kind
        else { return XCTFail("Missing disclosure") }
        XCTAssertTrue(detail.expanded)
        XCTAssertEqual(String(summary.characters), "🧪 Results")
        XCTAssertEqual(paragraphs(children), ["Review"])
        let task = try XCTUnwrap(children.first?.task)
        XCTAssertEqual(task.settingChecked(true, in: body, expected: body),
                       body.replacingOccurrences(of: "[ ] Review", with: "[x] Review"))
        guard case .disclosure(let inner, let title, let contents) = children.dropFirst().first?.kind
        else { return XCTFail("Missing nested disclosure") }
        XCTAssertFalse(inner.expanded)
        XCTAssertEqual(String(title.characters), "Inner & more")
        XCTAssertEqual(paragraphs(contents), ["Nested"])
        guard case .code(_, let sample) = children.last?.kind else { return XCTFail("Missing literal code") }
        XCTAssertEqual(sample, "</details>")
        guard case .rule = blocks.dropFirst(2).first?.kind else { return XCTFail("Missing outer rule") }
        XCTAssertEqual(paragraphs(blocks).first, "Before")
    }

    func testGitHubReferencesAndEmojiInProse() throws {
        let blocks = PullRequestMarkdownBlock.parse("""
        Fixes #12, other#4, @julius, @team/mobile, **abcdef1** and owner/repo@0123456789abcdef.
        Ship it :tada: :+1: with `:tada:` and [#13](https://example.com).
        user@example.com 1234567

        \\#55 #55 other\\#6
        """, baseURL: url)
        let text = blocks.reduce(into: AttributedString()) { text, block in
            if case .paragraph(let prose) = block.kind { text += prose }
        }
        let links = Dictionary(text.runs.compactMap { run in
            run.link.map { (String(text[run.range].characters), $0.absoluteString) }
        }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(links["#12"], "https://github.com/fixture/workspace/issues/12")
        XCTAssertEqual(links["other#4"], "https://github.com/other/workspace/issues/4")
        XCTAssertEqual(links["@julius"], "https://github.com/julius")
        XCTAssertEqual(links["@team/mobile"], "https://github.com/orgs/team/teams/mobile")
        XCTAssertEqual(links["abcdef1"], "https://github.com/fixture/workspace/commit/abcdef1")
        XCTAssertEqual(links["owner/repo@0123456"], "https://github.com/owner/repo/commit/0123456789abcdef")
        XCTAssertEqual(links["#13"], "https://example.com")
        XCTAssertNil(links["1234567"])
        XCTAssertNil(links["other#6"])
        XCTAssertEqual(links["#55"], "https://github.com/fixture/workspace/issues/55")
        XCTAssertEqual(text.runs.filter { $0.link == URL(string: "https://github.com/fixture/workspace/issues/55") }.count, 1)
        XCTAssertTrue(text.runs.contains { $0.link == nil && String(text[$0.range].characters).contains("#55") })
        XCTAssertTrue(String(text.characters).contains("Ship it 🎉 👍 with :tada:"))
    }

    private func paragraphs(_ blocks: [PullRequestMarkdownBlock]) -> [String] {
        blocks.compactMap { block in
            guard case .paragraph(let text) = block.kind else { return nil }
            return String(text.characters)
        }
    }
}

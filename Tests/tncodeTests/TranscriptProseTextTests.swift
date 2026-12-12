import AppKit
import SwiftUI
import XCTest
@testable import tncode

@MainActor
final class TranscriptProseTextTests: XCTestCase {
    private static let reply = """
    ## 原因

    **会話欄**のレイアウト計算が終わらなくなりました。`LazyVStack` は行の高さを見積もりで置き、スレッドを開いた直後にワーカーが起動すると見積もりが外れます。
    2行目は同じ段落に続きます。

    - 1つ目の項目は折り返すだけの長さがあり、[PR #65](https://github.com/fixture/app/pull/65) の説明にも書いてあります。
    - 2つ目
      - 入れ子の項目

    1. 番号付きの項目
    2. 次の項目
    7. 番号を数え直す項目

    最後の段落です。
    """

    func testConsecutiveProseBlocksShareOneTextView() throws {
        _ = NSApplication.shared
        let host = self.host(ChatMarkdownView(text: Self.reply), width: 480)
        let runs = textRuns(in: host)
        XCTAssertEqual(runs.count, 1)
        let text = try XCTUnwrap(runs.first).string
        XCTAssertTrue(text.hasPrefix("原因\n会話欄のレイアウト計算"))
        XCTAssertTrue(text.contains("\t•\t1つ目の項目"))
        XCTAssertTrue(text.contains("\t◦\t入れ子の項目"))
        // A list counts on from its first number.
        XCTAssertTrue(text.contains("\t3.\t番号を数え直す項目"))
        XCTAssertTrue(text.hasSuffix("最後の段落です。"))
    }

    func testOtherBlocksSplitTheProseAroundThem() {
        _ = NSApplication.shared
        let blocks = ChatMarkdownBlock.parse("""
        段落

        - 項目

        ```swift
        let value = 1
        ```

        > 引用

        続き

        ![図](https://example.org/a.png)

        - [ ] やること

        終わり
        """)
        XCTAssertEqual(ChatMarkdownView.runs(in: blocks), [0..<2, 2..<3, 3..<4, 4..<5, 5..<6, 6..<7, 7..<8])
        XCTAssertEqual(blocks.map(TranscriptProse.merges), [true, true, false, false, true, false, false, true])
    }

    /// The text a selection copies comes from the document's parts. Each segment of the text view has to be the
    /// part at its address, or a drag would highlight one text and copy another.
    func testEverySegmentIsTheDocumentPartAtItsAddress() throws {
        _ = NSApplication.shared
        let owner = TranscriptSelectionController()
        let host = self.host(ChatMarkdownView(text: Self.reply)
            .environment(\.transcriptSelectionRow, .init(owner: owner, index: 3)), width: 480)
        let view = try XCTUnwrap(textRuns(in: host).first)
        let segments = try XCTUnwrap(view.segments)
        let parts = ChatMarkdownBlock.parse(Self.reply).enumerated().flatMap { $1.selectionParts(row: 3, block: $0) }
        XCTAssertEqual(segments.map(\.start), parts.map(\.start))
        for (segment, part) in zip(segments, parts) {
            XCTAssertEqual((view.string as NSString).substring(with: segment.range), part.text)
        }
        XCTAssertEqual(segments.map(\.start), segments.map(\.start).sorted())
        XCTAssertTrue(view.owner === owner)
    }

    func testASelectionAcrossBlocksIsOneRangeAndStopsInsideItsLastPart() throws {
        _ = NSApplication.shared
        let host = self.host(ChatMarkdownView(text: Self.reply), width: 480)
        let view = try XCTUnwrap(textRuns(in: host).first)
        let segments = try XCTUnwrap(view.segments)
        // From inside the heading to two characters into the second bullet's text.
        let last = try XCTUnwrap(segments.first { $0.start.block == 2 && $0.start.line == 1 && $0.start.cell == 1 })
        var anchor = segments[0].start
        anchor.offset = 1
        var extent = last.start
        extent.offset = 2
        let ranges = view.selectionRanges(for: .init(anchor: anchor, extent: extent))
        XCTAssertEqual(ranges, [NSRange(location: 1, length: last.range.location + 2 - 1)])
        // A selection inside one part touches nothing else.
        var inner = last.start
        inner.offset = 1
        XCTAssertEqual(view.selectionRanges(for: .init(anchor: inner, extent: extent)),
                       [NSRange(location: last.range.location + 1, length: 1)])
        XCTAssertEqual(view.selectionRanges(for: .init(anchor: extent, extent: extent)), [])
        XCTAssertEqual(view.selectionRanges(for: nil), [])
    }

    func testAPointMapsToThePartUnderItAndBetweenPartsToTheOneBefore() throws {
        _ = NSApplication.shared
        let host = self.host(ChatMarkdownView(text: Self.reply), width: 480)
        let view = try XCTUnwrap(textRuns(in: host).first)
        let segments = try XCTUnwrap(view.segments)
        let layout = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        func point(before index: Int) -> NSPoint {
            let glyph = layout.glyphIndexForCharacter(at: index)
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            return NSPoint(x: rect.minX + 0.5 + view.textContainerOrigin.x, y: rect.midY + view.textContainerOrigin.y)
        }
        for segment in segments where segment.range.length > 2 {
            var expected = segment.start
            expected.offset = 2
            XCTAssertEqual(view.position(at: point(before: segment.range.location + 2)), expected)
        }
        // The tab before a list marker lies between the paragraph above and the marker.
        let marker = try XCTUnwrap(segments.first { $0.start.block == 2 && $0.start.cell == 0 })
        var endOfParagraph = segments[1].start
        endOfParagraph.offset = segments[1].range.length
        XCTAssertEqual(view.position(at: point(before: marker.range.location - 1)), endOfParagraph)
        var end = try XCTUnwrap(segments.last).start
        end.offset = try XCTUnwrap(segments.last).range.length
        XCTAssertEqual(view.position(at: NSPoint(x: 4, y: view.bounds.maxY + 10)), end)
        XCTAssertEqual(view.position(at: NSPoint(x: 4, y: view.bounds.minY - 10)), segments[0].start)
    }

    /// The run's paragraph styles stand in for the stack of views each block used to be: body text with half its
    /// line spacing above and below it, CSS's block margins between blocks, list items 4 apart, a marker in a column
    /// 20 wide and an item's text 2 or 4 past it. Each distance is the one TextKit leaves between the same lines with
    /// no space above any paragraph, plus the space the layout asks for there.
    func testARunSpacesItsBlocksAsTheirOwnViewsDid() throws {
        _ = NSApplication.shared
        for size in [14, 16, 20] {
            let context = "at size \(size)"
            let typography = T3Typography(interfaceSize: size)
            let scale = typography.scale
            let halfLeading = typography.bodyLineSpacing / 2
            let host = self.host(ChatMarkdownView(text: Self.reply + "\n\n### 小見出し\n\n見出しの下の段落")
                .t3Typography(typography), width: 320)
            let view = try XCTUnwrap(textRuns(in: host).first)
            XCTAssertEqual(textRuns(in: host).count, 1)
            let segments = try XCTUnwrap(view.segments)
            let placed = try lines(of: view, removingSpaceAbove: false)
            let plain = try lines(of: view, removingSpaceAbove: true)
            // Blocks: heading, paragraph, bulleted list, numbered list, paragraph, heading, paragraph.
            let aboveBlock: [Int: CGFloat] = [
                1: 10.4 + halfLeading - 18 * 0.1 * scale,  // under a heading, whose own line spacing is a tenth of its size
                2: 10.4, 3: 10.4, 4: 10.4,                  // between body blocks: the margin, the half leadings cancel
                5: 20 - halfLeading,                        // a heading's margin above it, less the paragraph's leading
                6: 10.4 + halfLeading - 16 * 0.1 * scale,
            ]
            for (previous, next) in zip(segments, segments.dropFirst()) {
                let between = "\(next.start.block).\(next.start.line).\(next.start.cell) \(context)"
                let added = placed.baseline(next.range.location) - placed.baseline(NSMaxRange(previous.range) - 1)
                    - (plain.baseline(next.range.location) - plain.baseline(NSMaxRange(previous.range) - 1))
                if next.start.block != previous.start.block {
                    XCTAssertEqual(added, try XCTUnwrap(aboveBlock[next.start.block]), accuracy: 0.01, between)
                } else if next.start.line != previous.start.line {
                    XCTAssertEqual(added, 4, accuracy: 0.01, between)
                } else {
                    XCTAssertEqual(added, 0, accuracy: 0.01, between)
                }
            }
            // Across the line: a paragraph at the edge, a bullet in the middle of its column and a number against
            // the column's right edge, each 20 further in for a nested item.
            for segment in segments {
                let glyphs = placed.layout.glyphRange(forCharacterRange: segment.range, actualCharacterRange: nil)
                let first = placed.layout.boundingRect(forGlyphRange: NSRange(location: glyphs.location, length: 1), in: placed.container)
                let nested: CGFloat = segment.start.block == 2 && segment.start.line == 2 ? 20 : 0
                let place = "\(segment.start.block).\(segment.start.line).\(segment.start.cell) \(context)"
                switch (segment.start.block, segment.start.cell) {
                case (2, 0):
                    XCTAssertEqual(placed.layout.boundingRect(forGlyphRange: glyphs, in: placed.container).midX, nested + 10, accuracy: 0.5, place)
                case (2, 1):
                    XCTAssertEqual(first.minX, nested + 22, accuracy: 0.01, place)
                    // A wrapped line of an item starts under the item's text.
                    if placed.baseline(NSMaxRange(segment.range) - 1) > placed.baseline(segment.range.location) {
                        let last = placed.layout.lineFragmentUsedRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
                        XCTAssertEqual(last.minX, nested + 22, accuracy: 0.01, place)
                    }
                case (3, 0):
                    XCTAssertEqual(placed.layout.boundingRect(forGlyphRange: glyphs, in: placed.container).maxX, 20, accuracy: 0.5, place)
                case (3, 1):
                    XCTAssertEqual(first.minX, 24, accuracy: 0.01, place)
                default:
                    XCTAssertEqual(first.minX, 0, accuracy: 0.01, place)
                }
            }
            // The first item wraps at this width, or the wrapped line above checked nothing.
            let wrapped = try XCTUnwrap(segments.first { $0.start.block == 2 && $0.start.cell == 1 })
            XCTAssertGreaterThan(placed.baseline(NSMaxRange(wrapped.range) - 1), placed.baseline(wrapped.range.location), context)
            // The run starts with a heading, which has no leading above it, and ends with a paragraph's half leading.
            let text = placed.layout.usedRect(for: placed.container).height
            XCTAssertEqual(host.fittingSize.height, ceil(text) + halfLeading, accuracy: 1, context)
        }
    }

    /// Inline code sits on a box with room on each side, under the code alone: a newline after the code carries
    /// none of it, so the box does not run on to the end of the line. Code that starts a paragraph or a list item has
    /// its box where the text's column starts, and the code after the room.
    func testInlineCodeHasABoxAroundTheCodeAlone() throws {
        _ = NSApplication.shared
        let reply = """
        段落の中の `client_id` です。

        - どのアプリか → `client_id`
        - `scope` は権限

        1. `first` で始まる項目

        `code` で始まる段落
        """
        let host = self.host(ChatMarkdownView(text: reply), width: 480)
        XCTAssertEqual(textRuns(in: host).count, 1)
        let view = try XCTUnwrap(textRuns(in: host).first)
        let storage = try XCTUnwrap(view.textStorage)
        let layout = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        let whole = NSRange(location: 0, length: storage.length)
        var spans: [NSRange] = []
        storage.enumerateAttribute(.inlineCodeFill, in: whole) { value, range, _ in
            if value != nil { spans.append(range) }
        }
        XCTAssertEqual(spans.map { (storage.string as NSString).substring(with: $0) },
                       ["client_id", "client_id", "scope", "first", "code"])
        storage.enumerateAttribute(.backgroundColor, in: whole) { value, _, _ in XCTAssertNil(value) }

        let boxes = TranscriptInlineCode.boxes(in: layout, container: container, characters: whole)
        XCTAssertEqual(boxes.count, spans.count)
        func x(_ index: Int) -> CGFloat {
            let glyph = layout.glyphIndexForCharacter(at: index)
            return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minX + layout.location(forGlyphAt: glyph).x
        }
        let padding = TranscriptInlineCode.padding
        for (box, span) in zip(boxes, spans) {
            let code = (storage.string as NSString).substring(with: span)
            let font = try XCTUnwrap(storage.attribute(.font, at: span.location, effectiveRange: nil) as? NSFont)
            let width = NSAttributedString(string: code, attributes: [.font: font]).size().width
            XCTAssertEqual(box.rect.minX, x(span.location) - padding, accuracy: 0.01, code)
            XCTAssertEqual(box.rect.width, width + padding * 2, accuracy: 0.5, code)
            let glyph = layout.glyphIndexForCharacter(at: span.location)
            let baseline = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + layout.location(forGlyphAt: glyph).y
            XCTAssertLessThan(box.rect.minY, baseline - font.ascender + 0.01, code)
            XCTAssertGreaterThan(box.rect.maxY, baseline - font.descender - 0.01, code)
        }
        // The bulleted item's text column, the numbered item's and the paragraph's.
        XCTAssertEqual(boxes[2].rect.minX, 22, accuracy: 0.01)
        XCTAssertEqual(boxes[3].rect.minX, 24, accuracy: 0.01)
        XCTAssertEqual(boxes[4].rect.minX, 0, accuracy: 0.01)
    }

    /// Inline code is set in the code family from Settings, and the characters that family lacks in the font the
    /// text storage finds for them. A Markdown intent left in the storage would put Menlo over both, and Menlo has
    /// no Japanese: the characters would take no room and draw nothing.
    func testJapaneseInInlineCodeIsDrawnInTheCodeFamily() throws {
        _ = NSApplication.shared
        var typography = T3Typography()
        typography.code = "Courier"
        let reply = """
        - `NinjaLock 施錠失敗監視`
        - **太字の `コード code`** と *斜体の `値`*
        """
        let host = self.host(ChatMarkdownView(text: reply).t3Typography(typography), width: 480)
        let view = try XCTUnwrap(textRuns(in: host).first)
        let storage = try XCTUnwrap(view.textStorage)
        let layout = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        let whole = NSRange(location: 0, length: storage.length)
        layout.ensureLayout(for: container)
        storage.enumerateAttribute(.inlinePresentationIntent, in: whole) { value, _, _ in XCTAssertNil(value) }

        let string = storage.string as NSString
        func x(_ index: Int) -> CGFloat { layout.location(forGlyphAt: layout.glyphIndexForCharacter(at: index)).x }
        for index in 0..<string.length {
            let character = string.substring(with: NSRange(location: index, length: 1))
            guard character != "\t", character != "\n" else { continue }
            XCTAssertNotEqual(layout.cgGlyph(at: layout.glyphIndexForCharacter(at: index)), 0, character)
        }
        let code = string.range(of: "NinjaLock 施錠失敗監視")
        let font = try XCTUnwrap(storage.attribute(.font, at: code.location, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(font.familyName, "Courier")
        XCTAssertEqual(font.pointSize, typography.monospacedNSFont(size: 12).pointSize)
        // Each Japanese character takes room of its own, and the box runs to the end of the last one.
        let first = string.range(of: "施").location
        for index in first..<NSMaxRange(code) - 1 { XCTAssertGreaterThan(x(index + 1), x(index) + 5) }
        let box = try XCTUnwrap(TranscriptInlineCode.boxes(in: layout, container: container, characters: code).first)
        XCTAssertGreaterThan(box.rect.maxX, x(NSMaxRange(code) - 1) + 5)

        let bold = string.range(of: "code")
        let boldFont = try XCTUnwrap(storage.attribute(.font, at: bold.location, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(boldFont.familyName, "Courier")
        XCTAssertTrue(NSFontManager.shared.traits(of: boldFont).contains(.boldFontMask))
    }

    func testAStreamedReplyRewritesOnlyWhatChanged() throws {
        _ = NSApplication.shared
        let first = "## 見出し\n\n最初の段落です。\n\n- 項目\n\n伸びていく段落"
        let host = self.host(ChatMarkdownView(text: first), width: 480)
        let view = try XCTUnwrap(textRuns(in: host).first)
        let storage = try XCTUnwrap(view.textStorage)
        var edits: [NSRange] = []
        let observer = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                                              object: storage, queue: nil) { _ in
            MainActor.assumeIsolated { edits.append(storage.editedRange) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        func show(_ text: String) {
            host.rootView = AnyView(ChatMarkdownView(text: text).frame(width: 480))
            host.layoutSubtreeIfNeeded()
        }

        show(first)
        XCTAssertEqual(edits, [], "The same reply rewrote its text.")

        let lastBlock = (storage.string as NSString).range(of: "伸びていく段落").location
        show(first + "、その続き")
        XCTAssertEqual(edits.count, 1)
        // The newline before the block that changed is written again with it.
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(edits.last).location, lastBlock - 1)
        XCTAssertTrue(storage.string.hasSuffix("伸びていく段落、その続き"))

        let end = storage.length
        show(first + "、その続き\n\n新しい段落")
        XCTAssertEqual(edits.count, 2)
        XCTAssertEqual(try XCTUnwrap(edits.last).location, end)
        XCTAssertTrue(textRuns(in: host).first === view)

        // What a fresh view shows for the same reply.
        let freshHost = self.host(ChatMarkdownView(text: first + "、その続き\n\n新しい段落"), width: 480)
        let fresh = try XCTUnwrap(textRuns(in: freshHost).first)
        XCTAssertTrue(storage.isEqual(to: try XCTUnwrap(fresh.textStorage)))
        XCTAssertEqual(view.segments, fresh.segments)
        XCTAssertEqual(host.fittingSize.height, freshHost.fittingSize.height, accuracy: 0.5)
    }

    func testAppearanceAndTypeChangesRestyleTheSameText() throws {
        _ = NSApplication.shared
        func reply(_ scheme: ColorScheme, _ size: Int) -> AnyView {
            AnyView(ChatMarkdownView(text: "[リンク](https://example.org) と本文")
                .environment(\.colorScheme, scheme)
                .t3Typography(T3Typography(interfaceSize: size))
                .frame(width: 320))
        }
        let host = NSHostingView(rootView: reply(.light, 14))
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        host.layoutSubtreeIfNeeded()
        let storage = try XCTUnwrap(textRuns(in: host).first?.textStorage)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, NSColor(T3Palette.light.link))
        host.rootView = reply(.dark, 14)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, NSColor(T3Palette.dark.link))
        host.rootView = reply(.dark, 20)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual((storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize,
                       T3Typography(interfaceSize: 20).interfaceNSFont(size: T3Type.body).pointSize)
    }

    /// The lines of `view`'s text at the width it is laid out for, as it shows them or with the space above every
    /// paragraph removed.
    private func lines(of view: TranscriptRunView, removingSpaceAbove: Bool) throws
        -> (layout: NSLayoutManager, container: NSTextContainer, baseline: (Int) -> CGFloat) {
        let text = NSMutableAttributedString(attributedString: try XCTUnwrap(view.textStorage))
        if removingSpaceAbove {
            text.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                guard let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle else { return }
                style.paragraphSpacingBefore = 0
                text.addAttribute(.paragraphStyle, value: style, range: range)
            }
        }
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: try XCTUnwrap(view.textContainer).size)
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        return (layout, container, { index in
            // The storage lives as long as the closure that reads its layout.
            _ = storage
            let glyph = layout.glyphIndexForCharacter(at: index)
            return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + layout.location(forGlyphAt: glyph).y
        })
    }

    /// A hosting view that has laid `content` out. A text view that grows after its first measurement is in place
    /// a pass later.
    private func host<Content: View>(_ content: Content, width: CGFloat) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(content.frame(width: width)))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 4000)
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        return host
    }

    private func textRuns(in view: NSView) -> [TranscriptRunView] {
        if let run = view as? TranscriptRunView { return [run] }
        return view.subviews.flatMap(textRuns)
    }
}

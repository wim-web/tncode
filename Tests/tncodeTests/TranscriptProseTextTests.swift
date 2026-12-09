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

    /// The run's paragraph styles stand in for the stack of views each block used to be. The lines of every part
    /// have to be where that stack puts them, at any width and type size. The stack rounds each text view's height up
    /// and its place to a whole point, so two parts next to each other may be a point and a half nearer or farther
    /// there.
    func testARunPlacesItsTextWhereEachBlocksOwnViewWould() throws {
        _ = NSApplication.shared
        let blocks = ChatMarkdownBlock.parse(Self.reply)
        for (width, size) in [(480, 14), (736, 14), (300, 14), (480, 18)] as [(CGFloat, Int)] {
            let context = "at width \(width), size \(size)"
            let typography = T3Typography(interfaceSize: size)
            let owner = TranscriptSelectionController()
            let separate = self.host(VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                    ChatMarkdownBlockView(block: block, emphasis: 0.9)
                        .environment(\.transcriptBlock, index)
                        .padding(.top, index == 0 ? 0 : ChatMarkdownView.gap(blocks[index - 1], block))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.transcriptSelectionRow, .init(owner: owner, index: 0))
            .t3Typography(typography), width: width)
            let merged = self.host(ChatMarkdownView(text: Self.reply)
                .environment(\.transcriptSelectionRow, .init(owner: owner, index: 0))
                .t3Typography(typography), width: width)
            let expected = try anchors(in: separate)
            let actual = try anchors(in: merged)
            XCTAssertEqual(textRuns(in: merged).count, 1)
            XCTAssertEqual(actual.map(\.address), expected.map(\.address), context)
            XCTAssertLessThanOrEqual(merged.fittingSize.height, separate.fittingSize.height + 0.5, context)
            XCTAssertGreaterThanOrEqual(merged.fittingSize.height, separate.fittingSize.height - CGFloat(expected.count), context)
            var before: (expected: NSPoint, actual: NSPoint)?
            for (place, other) in zip(expected, actual) {
                let part = "\(place.address) \(context)"
                // Where the part starts across the line, how far its last line is below its first and where that
                // line ends: its indent, its wrapping and its line spacing.
                XCTAssertEqual(other.first.x, place.first.x, accuracy: 1, part)
                XCTAssertEqual(other.last.x, place.last.x, accuracy: 1, part)
                XCTAssertEqual(other.last.y - other.first.y, place.last.y - place.first.y, accuracy: 0.5, part)
                // How far it starts below the part before it: the space between blocks and between list items.
                if let before {
                    XCTAssertEqual(other.first.y - before.actual.y, place.first.y - before.expected.y, accuracy: 1.5, part)
                } else {
                    XCTAssertEqual(other.first.y, place.first.y, accuracy: 1, part)
                }
                before = (place.last, other.last)
            }
        }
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

    private struct Address: Hashable, CustomStringConvertible {
        var description: String { "block \(block) line \(line) cell \(cell)" }
        let block: Int
        let line: Int
        let cell: Int
    }

    /// Where the first and last character of each part of the selection document is drawn in `host`, in reading
    /// order.
    private func anchors(in host: NSView) throws -> [(address: Address, first: NSPoint, last: NSPoint)] {
        var result: [(address: Address, first: NSPoint, last: NSPoint)] = []
        for view in textRuns(in: host) {
            let layout = try XCTUnwrap(view.layoutManager)
            let container = try XCTUnwrap(view.textContainer)
            layout.ensureLayout(for: container)
            func place(of index: Int) -> NSPoint {
                let glyph = layout.glyphIndexForCharacter(at: index)
                let line = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let location = layout.location(forGlyphAt: glyph)
                return view.convert(NSPoint(x: line.minX + location.x + view.textContainerOrigin.x,
                                            y: line.minY + location.y + view.textContainerOrigin.y), to: host)
            }
            let whole = TranscriptRunSegment(start: view.start, range: NSRange(location: 0, length: view.string.utf16.count))
            for segment in view.segments ?? [whole] where segment.range.length > 0 {
                result.append((Address(block: segment.start.block, line: segment.start.line, cell: segment.start.cell),
                               place(of: segment.range.location), place(of: NSMaxRange(segment.range) - 1)))
            }
        }
        return result.sorted { ($0.address.block, $0.address.line, $0.address.cell) < ($1.address.block, $1.address.line, $1.address.cell) }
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

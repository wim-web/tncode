import AppKit
import SwiftUI
import XCTest
@testable import tncode

@MainActor
final class TranscriptTableTextTests: XCTestCase {
    private static let table = """
    | 操作 | 中央値 | 補足 |
    | --- | --- | --- |
    | スクロール1回 | 7.89 ms | **変更前**は `11.05` ms でした |
    | スレッド切り替え | 71.66 ms | [PR #97](https://github.com/fixture/app/pull/97) |
    | キー入力 | 0.69 ms |
    |  | 4.52 ms | ストリーミング1チャンク | 余分なセル |
    """

    func testATableIsOneTextViewWithARowOnEachLine() throws {
        _ = NSApplication.shared
        let host = self.host(ChatMarkdownView(text: Self.table), width: 480)
        let runs = textRuns(in: host)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(try XCTUnwrap(runs.first).string, """
        操作\t中央値\t補足
        スクロール1回\t7.89 ms\t変更前は 11.05 ms でした
        スレッド切り替え\t71.66 ms\tPR #97
        キー入力\t0.69 ms
        \t4.52 ms\tストリーミング1チャンク\t余分なセル
        """)
    }

    func testTableKeepsLastRowVisibleWithAnImageOrItsMarkdownInCode() throws {
        _ = NSApplication.shared
        for cell in ["`![alt](path)`", "![alt](path)"] {
            let text = """
            | 方法 | 用途 |
            | --- | --- |
            | Markdown \(cell) | 画像・スクリーンショット |
            | Codex独自の `visualize` 記法 | HTMLファイル |
            | MCP `show_widget` | UIモック・図・HTML |

            次の段落
            """
            let host = self.host(ChatMarkdownView(text: text).fixedSize(horizontal: false, vertical: true), width: 732)
            let last = try XCTUnwrap(textRuns(in: host).first { $0.string.contains("show_widget") })
            let viewport = try XCTUnwrap(last.enclosingScrollView?.contentView)
            XCTAssertLessThanOrEqual(last.convert(last.bounds, to: viewport).maxY, viewport.bounds.maxY, cell)
        }
    }

    func testImageExamplesStayInOneTableTextView() throws {
        _ = NSApplication.shared
        let text = #"""
        | `![alt](path)` | 用途 |
        | --- | --- |
        | \![example] | 説明 |
        """#
        let host = self.host(ChatMarkdownView(text: text), width: 480)
        XCTAssertEqual(textRuns(in: host).map(\.string), ["![alt](path)\t用途\n![example]\t説明"])
    }

    func testImageTableSizesToThePreviewsBeforeTheNextParagraph() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let square = ImageRenderer(content: Color.blue.frame(width: 1254, height: 1254))
        let png = NSBitmapImageRep(cgImage: try XCTUnwrap(square.cgImage))
        try XCTUnwrap(png.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("tile.png"))

        let text = """
        | A | B | C |
        |---|---|---|
        | ![Tile](tile.png) | ![Tile](tile.png) | ![Tile](tile.png) |

        After
        """
        let host = host(ChatMarkdownView(text: text)
            .environment(\.chatVisualizationDirectory, folder.path)
            .fixedSize(horizontal: false, vertical: true), width: 728)
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            let runs = textRuns(in: host)
            if !runs.contains(where: { $0.string == "Tile" }) {
                let header = try XCTUnwrap(runs.first { $0.string == "A" })
                let after = try XCTUnwrap(runs.first { $0.string == "After" })
                let distance = after.convert(after.bounds, to: host).minY - header.convert(header.bounds, to: host).maxY
                let previewHeight: CGFloat = 480
                XCTAssertGreaterThan(distance, previewHeight)
                XCTAssertLessThan(distance, previewHeight + 60)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("The table images never loaded.")
    }

    func testATableWithAnImageKeepsAViewForEachCell() {
        _ = NSApplication.shared
        let text = "| 図 | 説明 |\n| --- | --- |\n| ![図](https://example.org/a.png) | 本文 |"
        guard case .table(let header, let rows)? = ChatMarkdownBlock.parse(text).first else { return XCTFail("Not a table.") }
        XCTAssertFalse(TranscriptTable.merges(header: header, rows: rows))
        XCTAssertGreaterThan(textRuns(in: host(ChatMarkdownView(text: text), width: 480)).count, 1)
    }

    /// The text a selection copies comes from the document's parts. Each segment of the text view has to be the
    /// cell at its address, or a drag would highlight one text and copy another.
    func testEveryCellIsTheDocumentPartAtItsAddress() throws {
        _ = NSApplication.shared
        let owner = TranscriptSelectionController()
        let reply = "表の前の段落\n\n" + Self.table
        let host = self.host(ChatMarkdownView(text: reply)
            .environment(\.transcriptSelectionRow, .init(owner: owner, index: 2)), width: 480)
        let view = try XCTUnwrap(textRuns(in: host).first { $0.string.contains("\t") })
        let segments = try XCTUnwrap(view.segments)
        let parts = ChatMarkdownBlock.parse(reply)[1].selectionParts(row: 2, block: 1)
        XCTAssertEqual(segments.map(\.start), parts.map(\.start))
        for (segment, part) in zip(segments, parts) {
            XCTAssertEqual((view.string as NSString).substring(with: segment.range), part.text)
        }
        // From the middle of one cell to the middle of the next: the tab between them is in the range.
        var anchor = segments[3].start
        anchor.offset = 2
        var extent = segments[4].start
        extent.offset = 3
        XCTAssertEqual(view.selectionRanges(for: .init(anchor: anchor, extent: extent)),
                       [NSRange(location: segments[3].range.location + 2, length: segments[4].range.location + 3 - segments[3].range.location - 2)])
    }

    /// The tab stops and paragraph spacing stand in for the grid of text views the table used to be: a column as wide
    /// as its widest cell, 12 on each side of a cell that has a neighbour there, the header 8.8 from the rules above
    /// and below it and the other rows 7.2, and a rule 1 thick under every row.
    func testATablePlacesItsCellsAndRulesAsTheGridDid() throws {
        _ = NSApplication.shared
        for size in [14, 18] {
            let context = "at size \(size)"
            let host = self.host(ChatMarkdownView(text: Self.table).t3Typography(T3Typography(interfaceSize: size)), width: 900)
            let view = try XCTUnwrap(textRuns(in: host).first as? TranscriptTableText.View)
            let segments = try XCTUnwrap(view.segments)
            let layout = try XCTUnwrap(view.layoutManager)
            let container = try XCTUnwrap(view.textContainer)
            func box(_ segment: TranscriptRunSegment) -> NSRect {
                layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: segment.range, actualCharacterRange: nil), in: container)
            }
            func line(_ row: Int) throws -> (top: CGFloat, bottom: CGFloat) {
                // A row's line without the space above it: every cell of a row is on that line.
                let start = try XCTUnwrap(segments.first { $0.start.line == row }).range.location
                let glyph = layout.glyphIndexForCharacter(at: start)
                let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
                let used = layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
                return (fragment.maxY - used.height, fragment.maxY)
            }

            // Columns: a row of four cells and a row of two, so the last cell of a row is not always the last column.
            let counts = Dictionary(grouping: segments, by: \.start.line).mapValues(\.count)
            var widths = [CGFloat](repeating: 0, count: 4)
            for segment in segments {
                let count = try XCTUnwrap(counts[segment.start.line])
                let last = segment.start.cell == count - 1
                let width = segment.range.length > 0 ? ceil(box(segment).width) : 0
                widths[segment.start.cell] = max(widths[segment.start.cell], width + (last ? 0 : 12))
            }
            var left: [CGFloat] = [0]
            for width in widths.dropLast() { left.append(try XCTUnwrap(left.last) + width + 12) }
            for segment in segments where segment.range.length > 0 {
                XCTAssertEqual(box(segment).minX, left[segment.start.cell], accuracy: 0.01,
                               "row \(segment.start.line) column \(segment.start.cell) \(context)")
            }
            XCTAssertEqual(view.frame.width, ceil(widths.reduce(0, +) + 12 * 3), accuracy: 0.01, context)

            // Rows and rules, down the view.
            let rules = view.rules
            XCTAssertEqual(rules.count, 5, context)
            var top = view.textContainerOrigin.y
            XCTAssertEqual(top, 8.8, accuracy: 0.01, context)
            for row in 0..<5 {
                let padding: CGFloat = row == 0 ? 8.8 : 7.2
                let text = try line(row)
                XCTAssertEqual(view.textContainerOrigin.y + text.top, top, accuracy: 0.01, "row \(row) \(context)")
                XCTAssertEqual(rules[row].minY, view.textContainerOrigin.y + text.bottom + padding, accuracy: 0.01, "rule \(row) \(context)")
                XCTAssertEqual(rules[row].height, 1, context)
                XCTAssertEqual(rules[row].width, view.frame.width, context)
                // Every row under the header has 7.2 above its text.
                top = rules[row].maxY + 7.2
            }
            XCTAssertEqual(view.frame.height, ceil(try XCTUnwrap(rules.last).maxY), accuracy: 0.01, context)
        }
    }

    /// Code that starts a cell has room for its box before it: the box starts where the column does, the code after
    /// the room, and the room counts in the column's width.
    func testCodeThatStartsACellHasItsBoxAtTheColumn() throws {
        _ = NSApplication.shared
        let text = "| 名前 | 値 |\n| --- | --- |\n| `client_id` | `abc` と説明 |\n| scope | 説明 |"
        let host = self.host(ChatMarkdownView(text: text), width: 600)
        let view = try XCTUnwrap(textRuns(in: host).first as? TranscriptTableText.View)
        let segments = try XCTUnwrap(view.segments)
        let layout = try XCTUnwrap(view.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        let boxes = TranscriptInlineCode.boxes(in: layout, container: container,
                                               characters: NSRange(location: 0, length: view.string.utf16.count))
        XCTAssertEqual(boxes.count, 2)
        let first = try XCTUnwrap(boxes.first).rect
        let second = try XCTUnwrap(boxes.last).rect
        func left(_ line: Int, _ cell: Int) throws -> CGFloat {
            let segment = try XCTUnwrap(segments.first { $0.start.line == line && $0.start.cell == cell })
            let glyph = layout.glyphIndexForCharacter(at: segment.range.location)
            return layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minX + layout.location(forGlyphAt: glyph).x
        }
        let padding = TranscriptInlineCode.padding
        XCTAssertEqual(try left(0, 0), 0, accuracy: 0.01)
        XCTAssertEqual(first.minX, 0, accuracy: 0.01)
        XCTAssertEqual(try left(1, 0), padding, accuracy: 0.01)
        let column = try left(0, 1)
        XCTAssertEqual(second.minX, column, accuracy: 0.01)
        XCTAssertEqual(try left(1, 1), column + padding, accuracy: 0.01)
        XCTAssertEqual(try left(2, 1), column, accuracy: 0.01)
        // The grid's padding after the widest cell and before the next column lies between the box and the column.
        XCTAssertGreaterThanOrEqual(column - first.maxX, TranscriptTable.cellPadding * 2)
    }

    /// A table sits in a horizontal lane that takes a vertical wheel and can scroll nowhere with it, so the
    /// transcript behind it could not be scrolled from over the table. The run under the pointer hands a
    /// vertical wheel to that transcript; a horizontal wheel, a Shift-held wheel and a gesture that starts
    /// sideways stay with the lane.
    func testVerticalWheelOverATableForwardsToTheTranscript() throws {
        _ = NSApplication.shared
        let scroll = WheelRecordingScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 2000))
        let host = NSHostingView(rootView: ChatMarkdownView(text: Self.table).frame(width: 300))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 2000)
        scroll.documentView = host
        host.layoutSubtreeIfNeeded()
        let run = try XCTUnwrap(textRuns(in: host).first)
        let lane = try XCTUnwrap(run.enclosingScrollView)
        XCTAssertEqual(lane.frame.width, 300)
        XCTAssertGreaterThan(run.frame.width, lane.frame.width)

        let vertical = try wheel(vertical: -20, horizontal: 2)
        run.scrollWheel(with: vertical)
        run.scrollWheel(with: try wheel(vertical: 2, horizontal: 14))
        run.scrollWheel(with: try wheel(vertical: -14, flags: .maskShift))
        let gesture = try [
            wheel(vertical: -10, phase: .began), wheel(vertical: -2, horizontal: 3, phase: .changed),
            wheel(phase: .ended), wheel(vertical: -1, horizontal: 2, momentum: .begin),
            wheel(momentum: .end)
        ]
        for event in gesture { run.scrollWheel(with: event) }
        let sideways = try [
            wheel(vertical: -2, horizontal: 10, phase: .began), wheel(vertical: -20, phase: .changed),
            wheel(phase: .ended)
        ]
        for event in sideways { run.scrollWheel(with: event) }
        XCTAssertEqual(scroll.events, [vertical] + gesture)
    }

    func testHorizontalScrollAreaStopsAtTheTableEdge() throws {
        _ = NSApplication.shared
        for cell in ["1", "![図](https://example.org/a.png)"] {
            let text = "| A | B |\n| --- | --- |\n| \(cell) | 2 |"
            let host = self.host(ChatMarkdownView(text: text), width: 500)
            let runs = textRuns(in: host)
            let lane = try XCTUnwrap(runs.first?.enclosingScrollView)
            let viewport = lane.convert(lane.bounds, to: host)
            let rightEdge = try XCTUnwrap(runs.map { $0.convert($0.bounds, to: host).maxX }.max())
            XCTAssertGreaterThanOrEqual(viewport.maxX, rightEdge)
            let beside = NSPoint(x: rightEdge + 10, y: viewport.midY)
            XCTAssertLessThan(beside.x, host.bounds.maxX)
            XCTAssertNil(lane.hitTest(host.convert(beside, to: lane.superview)), cell)
        }
    }

    func testVerticalWheelOverAGridTableCellForwardsToTheTranscript() throws {
        _ = NSApplication.shared
        let text = "| 図 | 説明 |\n| --- | --- |\n| ![図](https://example.org/a.png) | 本文 |"
        let scroll = WheelRecordingScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 2000))
        let host = NSHostingView(rootView: ChatMarkdownView(text: text).frame(width: 300))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 2000)
        scroll.documentView = host
        host.layoutSubtreeIfNeeded()
        let run = try XCTUnwrap(textRuns(in: host).first)
        let vertical = try wheel(vertical: -20)
        run.scrollWheel(with: vertical)
        XCTAssertEqual(scroll.events, [vertical])
    }

    /// Prose sits in the transcript scroll view itself, which can scroll up and down: its wheel goes there as
    /// it always did, not to a scroll view beyond it.
    func testVerticalWheelOverProseStaysWithItsOwnScrollView() throws {
        _ = NSApplication.shared
        let beyond = WheelRecordingScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 2000))
        let scroll = WheelRecordingScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        let host = NSHostingView(rootView: ChatMarkdownView(text: "表ではない返信の文面です。").frame(width: 300))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 2000)
        scroll.documentView = host
        beyond.documentView = scroll
        host.layoutSubtreeIfNeeded()
        let run = try XCTUnwrap(textRuns(in: host).first)
        let vertical = try wheel(vertical: -20)
        run.scrollWheel(with: vertical)
        XCTAssertEqual(scroll.events, [vertical])
        XCTAssertTrue(beyond.events.isEmpty)
    }

    func testAppearanceChangesRestyleTheTable() throws {
        _ = NSApplication.shared
        func reply(_ scheme: ColorScheme) -> AnyView {
            AnyView(ChatMarkdownView(text: "| [リンク](https://example.org) |\n| --- |\n| 本文 |")
                .environment(\.colorScheme, scheme)
                .frame(width: 320))
        }
        let host = NSHostingView(rootView: reply(.light))
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        host.layoutSubtreeIfNeeded()
        let storage = try XCTUnwrap(textRuns(in: host).first?.textStorage)
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, NSColor(T3Palette.light.link))
        host.rootView = reply(.dark)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, NSColor(T3Palette.dark.link))
    }

    private func host<Content: View>(_ content: Content, width: CGFloat) -> NSHostingView<AnyView> {
        let host = NSHostingView(rootView: AnyView(content.frame(width: width)))
        host.frame = NSRect(x: 0, y: 0, width: width, height: 2000)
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

    private func wheel(vertical: Int32 = 0, horizontal: Int32 = 0, flags: CGEventFlags = [],
                       phase: CGScrollPhase? = nil, momentum: CGMomentumScrollPhase = .none) throws -> NSEvent {
        let cgEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                            wheel1: vertical, wheel2: horizontal, wheel3: 0))
        cgEvent.flags = flags
        if let phase { cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue)) }
        cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
        return try XCTUnwrap(NSEvent(cgEvent: cgEvent))
    }
}

private final class WheelRecordingScrollView: NSScrollView {
    var events: [NSEvent] = []

    override func scrollWheel(with event: NSEvent) {
        events.append(event)
    }
}

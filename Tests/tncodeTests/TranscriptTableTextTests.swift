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

    /// The tab stops and paragraph spacing stand in for the grid of text views the table used to be. The grid rounds
    /// each text view's place to a whole point, so two rows may be a point and a half nearer or farther there.
    func testATablePlacesItsCellsWhereTheGridWould() throws {
        _ = NSApplication.shared
        guard case .table(let header, let rows)? = ChatMarkdownBlock.parse(Self.table).first else { return XCTFail("Not a table.") }
        for size in [14, 18] {
            let typography = T3Typography(interfaceSize: size)
            let owner = TranscriptSelectionController()
            let grid = self.host(ChatMarkdownTableGrid(header: header, rows: rows, palette: T3Palette(.light), emphasis: 0.9)
                .fixedSize()
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.transcriptSelectionRow, .init(owner: owner, index: 0))
                .t3Typography(typography), width: 900)
            let text = self.host(TranscriptTableText(header: header, rows: rows, emphasis: 0.9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .environment(\.transcriptSelectionRow, .init(owner: owner, index: 0))
                .t3Typography(typography), width: 900)
            let expected = try anchors(in: grid)
            let actual = try anchors(in: text)
            XCTAssertEqual(textRuns(in: text).count, 1)
            XCTAssertEqual(actual.map(\.address), expected.map(\.address), "size \(size)")
            XCTAssertEqual(text.fittingSize.height, grid.fittingSize.height, accuracy: 1.5, "size \(size)")
            XCTAssertEqual(try XCTUnwrap(textRuns(in: text).first).frame.width,
                           try XCTUnwrap(textRuns(in: grid).map { $0.convert($0.bounds, to: grid).maxX }.max()), accuracy: 1,
                           "size \(size)")
            var above: (expected: CGFloat, actual: CGFloat)?
            var line = 0
            for (place, other) in zip(expected, actual) {
                let cell = "\(place.address) size \(size)"
                XCTAssertEqual(other.first.x, place.first.x, accuracy: 1, cell)
                XCTAssertEqual(other.last.x, place.last.x, accuracy: 1, cell)
                XCTAssertEqual(other.last.y, other.first.y, accuracy: 0.5, cell)
                if place.address.line != line, let above {
                    XCTAssertEqual(other.first.y - above.actual, place.first.y - above.expected, accuracy: 1.5, cell)
                }
                if place.address.cell == 0 {
                    above = (place.first.y, other.first.y)
                    line = place.address.line
                }
            }
        }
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

    private struct Address: Hashable, CustomStringConvertible {
        let line: Int
        let cell: Int
        var description: String { "row \(line) column \(cell)" }
    }

    /// Where the first and last character of each cell with text is drawn in `host`, in reading order.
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
                result.append((Address(line: segment.start.line, cell: segment.start.cell),
                               place(of: segment.range.location), place(of: NSMaxRange(segment.range) - 1)))
            }
        }
        return result.sorted { ($0.address.line, $0.address.cell) < ($1.address.line, $1.address.cell) }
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
}

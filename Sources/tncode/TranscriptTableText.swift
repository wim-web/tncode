import SwiftUI

/// A reply's table as one text: each row is a paragraph, and each column starts at a tab stop past the widest cell
/// of the column before it.
///
/// The table used to be a grid with a text view in every cell, and a row of the transcript pays for each of its
/// text views (`TranscriptProse` says how). The text sits where the grid put it: the header 8.8 from the rules above
/// and below it, the other rows 7.2, 12 on each side of a cell that has a neighbour there, and a rule 1 thick under
/// every row.
enum TranscriptTable {
    static let cellPadding: CGFloat = 12
    static let rule: CGFloat = 1

    /// The space between a row's text and the rules above and below it.
    static func padding(row: Int) -> CGFloat { row == 0 ? 8.8 : 7.2 }

    /// Whether the table's cells are text alone. A table with an image in a cell keeps the grid of its own views.
    static func merges(header: [String], rows: [[String]]) -> Bool {
        func hasImage(_ cell: String) -> Bool {
            cell.contains("![") && ChatMarkdownInlinePart.parts(in: cell).contains { $0.image != nil }
        }
        return !header.contains(where: hasImage) && !rows.contains { $0.contains(where: hasImage) }
    }

    struct Layout {
        let text: NSAttributedString
        /// The selection document's parts: a cell is at the line of its row and the cell of its column.
        let parts: [TranscriptProse.Part]
        /// Where each row's text starts in `text`.
        let rows: [Int]
        let width: CGFloat
    }

    @MainActor
    static func layout(header: [String], rows: [[String]], style: TranscriptProse.Style) -> Layout {
        let palette = style.palette
        let color = NSColor(palette.foreground.opacity(style.emphasis))
        let font = style.typography.interfaceNSFont(size: T3Type.body)
        let cells = ([header] + rows).enumerated().map { line, texts in
            texts.map {
                SelectableTranscriptText.styled(ChatMarkdownBlock.inline($0), color: color, weight: line == 0 ? .semibold : .regular,
                                                linkifies: style.linkifies, directory: style.directory,
                                                typography: style.typography, palette: palette)
            }
        }
        // A column is as wide as its widest cell, to the whole point above as the grid's text views were, with the
        // padding after it. The last cell of a row has no padding after it, also in a row shorter than the others.
        // A cell that starts with inline code also has the room before the code's box (`TranscriptInlineCode`).
        var columns = [CGFloat](repeating: 0, count: cells.map(\.count).max() ?? 0)
        var measured = widths(of: cells.flatMap { $0 }).makeIterator()
        for row in cells {
            for (column, cell) in row.enumerated() {
                let width = ceil((measured.next() ?? 0) + TranscriptInlineCode.leadingRoom(cell))
                columns[column] = max(columns[column], width + (column == row.count - 1 ? 0 : cellPadding))
            }
        }
        // Every column but the first has padding before its text, where its tab stop is.
        var stops: [NSTextTab] = []
        var x: CGFloat = 0
        for width in columns.dropLast() {
            x += width + cellPadding
            stops.append(NSTextTab(textAlignment: .left, location: x))
        }

        let text = NSMutableAttributedString()
        var parts: [TranscriptProse.Part] = []
        var starts: [Int] = []
        for (line, row) in cells.enumerated() {
            if line > 0 { text.append(TranscriptProse.newline(after: text)) }
            let start = text.length
            starts.append(start)
            let content = NSMutableAttributedString()
            for (column, cell) in row.enumerated() {
                if column > 0 { content.append(NSAttributedString(string: "\t", attributes: [.font: font])) }
                parts.append(.init(line: line, cell: column, range: NSRange(location: start + content.length, length: cell.length)))
                content.append(cell)
            }
            // A row of empty cells still needs a character to carry its paragraph style.
            if content.length == 0 { content.append(NSAttributedString(string: "\u{200B}", attributes: [.font: font])) }
            let paragraph = NSMutableParagraphStyle()
            paragraph.tabStops = stops
            paragraph.lineBreakMode = .byClipping
            // Under the row above: its padding, its rule and this row's padding. TextKit gives the first paragraph
            // of a text no space above, so the view starts the text below the header's.
            paragraph.paragraphSpacingBefore = line == 0 ? 0 : padding(row: line - 1) + rule + padding(row: line)
            content.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: content.length))
            TranscriptInlineCode.indent(content)
            text.append(content)
        }
        return Layout(text: text, parts: parts, rows: starts,
                      width: columns.reduce(0, +) + cellPadding * CGFloat(max(0, columns.count - 1)))
    }

    /// One TextKit stack measures every cell of a table in one pass, each as a line of its own.
    @MainActor private static let measurer: (storage: NSTextStorage, layout: NSLayoutManager, container: NSTextContainer) = {
        let container = NSTextContainer(containerSize: CGSize(width: 10_000_000, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(layout)
        return (storage, layout, container)
    }()

    @MainActor
    private static func widths(of cells: [NSAttributedString]) -> [CGFloat] {
        let lines = NSMutableAttributedString()
        for (index, cell) in cells.enumerated() {
            if index > 0 { lines.append(NSAttributedString(string: "\n")) }
            lines.append(cell)
        }
        measurer.storage.setAttributedString(lines)
        defer { measurer.storage.setAttributedString(NSAttributedString()) }
        measurer.layout.ensureLayout(for: measurer.container)
        var location = 0
        return cells.map { cell in
            defer { location += cell.length + 1 }
            guard cell.length > 0 else { return 0 }
            let glyph = measurer.layout.glyphIndexForCharacter(at: location)
            return measurer.layout.lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil).width
        }
    }
}

/// The text view of a table in a reply. It is as wide as the table, whatever width it is offered: the table
/// scrolls sideways in its lane.
struct TranscriptTableText: NSViewRepresentable {
    let header: [String]
    let rows: [[String]]
    let emphasis: Double

    @Environment(\.transcriptSelectionRow) private var row
    @Environment(\.transcriptBlock) private var block
    @Environment(\.t3Typography) private var typography
    @Environment(\.t3Themes) private var themes
    @Environment(\.colorScheme) private var colorScheme
    /// The thread's folder, which a file path in the text is read against (ChatFileLink).
    @Environment(\.chatVisualizationDirectory) private var directory

    final class View: TranscriptRunView {
        private struct Shown: Equatable {
            let header: [String]
            let rows: [[String]]
            let style: TranscriptProse.Style
        }

        private var shown: Shown?
        private var layout: TranscriptTable.Layout?
        private var ruleColor = NSColor.clear
        fileprivate private(set) var size = CGSize.zero

        fileprivate func show(header: [String], rows: [[String]], style: TranscriptProse.Style) {
            let next = Shown(header: header, rows: rows, style: style)
            guard next != shown, let layoutManager, let textContainer else { return }
            shown = next
            let layout = TranscriptTable.layout(header: header, rows: rows, style: style)
            self.layout = layout
            ruleColor = NSColor(style.palette.border.opacity(0.6))
            setText(layout.text, trackPullRequests: style.linkifies)
            // A row is one line however long, and the text is as wide as the table: a selection that runs to the
            // end of a row ends at the table's edge.
            textContainer.size = NSSize(width: max(1, ceil(layout.width)), height: .greatestFiniteMagnitude)
            layoutManager.ensureLayout(for: textContainer)
            // The last row's padding and rule lie under the text.
            let last = layout.rows.count - 1
            size = CGSize(width: ceil(layout.width),
                          height: ceil(TranscriptTable.padding(row: 0) + layoutManager.usedRect(for: textContainer).height
                                       + TranscriptTable.padding(row: last) + TranscriptTable.rule))
            needsDisplay = true
        }

        fileprivate func configure(row: TranscriptSelectionRow?, block: Int) {
            let index = row?.index ?? 0
            owner = row?.owner
            start = .init(row: index, block: block)
            segments = layout?.parts.map {
                TranscriptRunSegment(start: .init(row: index, block: block, line: $0.line, cell: $0.cell), range: $0.range)
            }
            owner?.register(self)
        }

        /// The header's text starts its padding below the view's top. An inset would do, but the text view moves an
        /// inset to a whole point.
        override var textContainerOrigin: NSPoint { NSPoint(x: 0, y: TranscriptTable.padding(row: 0)) }

        /// The rule under each row, across the table.
        var rules: [NSRect] {
            guard let layout, let layoutManager else { return [] }
            func line(_ row: Int) -> NSRect {
                layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: layout.rows[row]), effectiveRange: nil)
            }
            return layout.rows.indices.map { row in
                // The space above the next row's text starts with this row's padding and its rule.
                let top = row + 1 < layout.rows.count ? line(row + 1).minY : line(row).maxY
                return NSRect(x: 0, y: textContainerOrigin.y + top + TranscriptTable.padding(row: row),
                              width: bounds.width, height: TranscriptTable.rule)
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            ruleColor.setFill()
            for rule in rules where rule.intersects(dirtyRect) {
                backingAlignedRect(rule, options: .alignAllEdgesNearest).fill()
            }
        }
    }

    func makeNSView(context: Context) -> View {
        let view = View(usingTextLayoutManager: false)
        view.prepareToShowText()
        // The view gives the container the table's width.
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        return view
    }

    func updateNSView(_ view: View, context: Context) {
        view.show(header: header, rows: rows,
                  style: .init(typography: typography, themes: themes, colorScheme: colorScheme, emphasis: emphasis,
                               linkifies: row != nil, directory: directory))
        view.configure(row: row, block: block)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: View, context: Context) -> CGSize? {
        nsView.size
    }
}

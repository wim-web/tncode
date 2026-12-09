import SwiftUI

/// A run of a reply's paragraphs, headings and lists as one text.
///
/// Each of these blocks, each list marker and each list item used to be a text view of its own in the row. SwiftUI
/// measures and places every platform view in a row one by one, so a reply cost the main thread in proportion to
/// their number: a long reply made thirty of them, and most of the time it took to reach the screen went into the
/// views and not into its text. A run lays its blocks out with paragraph styles instead, at the places their own
/// views would give them.
enum TranscriptProse {
    struct Style: Equatable {
        let typography: T3Typography
        let themes: T3ThemeChoice
        let colorScheme: ColorScheme
        /// The share of the foreground colour that body text takes.
        let emphasis: Double
        /// A transcript row links the pull requests and files its text names.
        let linkifies: Bool
        let directory: String?

        var palette: T3Palette { T3Palette(colorScheme, themes) }
        var bodySpacing: CGFloat { T3Type.bodyLineSpacing * typography.scale }
    }

    /// One part of the selection document in a piece's text.
    struct Part: Equatable {
        let line: Int
        let cell: Int
        let range: NSRange
    }

    /// One block's text, without the newline that ends it, and where the selection document's parts lie in it.
    struct Piece {
        let block: ChatMarkdownBlock
        let text: NSAttributedString
        let parts: [Part]
    }

    /// Whether `block` is text a run can hold. A block with an image or a task box keeps its own views.
    static func merges(_ block: ChatMarkdownBlock) -> Bool {
        switch block {
        case .paragraph(let text), .heading(_, let text):
            !text.contains("![")
        case .list(_, _, let items):
            items.allSatisfy { $0.task == nil && !$0.text.contains("![") }
        case .visualization, .code, .quote, .rule, .table:
            false
        }
    }

    /// The space a block's own view leaves above its first line and below its last: body text has half its line
    /// spacing on each side, as CSS's half-leading does, and a heading has none.
    static func inset(_ block: ChatMarkdownBlock?, _ typography: T3Typography) -> CGFloat {
        switch block {
        case .paragraph?, .list?: T3Type.bodyLineSpacing * typography.scale / 2
        default: 0
        }
    }

    /// The spacing between a block's lines, which TextKit also leaves under its last line when another paragraph
    /// follows in the same text.
    private static func lineSpacing(_ block: ChatMarkdownBlock, _ typography: T3Typography) -> CGFloat {
        switch block {
        case .heading(let level, _): ChatMarkdownBlock.headingSize(level) * 0.1 * typography.scale
        default: T3Type.bodyLineSpacing * typography.scale
        }
    }

    /// `block` as a piece of a run in which `previous` comes before it.
    static func piece(for block: ChatMarkdownBlock, after previous: ChatMarkdownBlock?, style: Style) -> Piece {
        let palette = style.palette
        let body = NSColor(palette.foreground.opacity(style.emphasis))
        // The distance from the block before, less the line spacing TextKit already leaves under that block.
        let above = previous.map {
            inset($0, style.typography) + ChatMarkdownView.gap($0, block) + inset(block, style.typography)
                - lineSpacing($0, style.typography)
        } ?? 0
        func inline(_ source: String, color: NSColor, size: CGFloat = T3Type.body,
                    weight: Font.Weight = .regular) -> NSMutableAttributedString {
            SelectableTranscriptText.styled(ChatMarkdownBlock.inline(source), color: color, size: size, weight: weight,
                                            linkifies: style.linkifies, directory: style.directory,
                                            typography: style.typography, palette: palette)
        }
        func paragraph(above: CGFloat, _ configure: (NSMutableParagraphStyle) -> Void = { _ in }) -> NSParagraphStyle {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = lineSpacing(block, style.typography)
            paragraph.paragraphSpacingBefore = above
            configure(paragraph)
            return paragraph
        }
        /// Lays `content` out with `first` up to its first line break and with `rest` after it.
        func layOut(_ content: NSMutableAttributedString, first: NSParagraphStyle, rest: NSParagraphStyle) {
            let full = NSRange(location: 0, length: content.length)
            content.addAttribute(.paragraphStyle, value: rest, range: full)
            let opening = (content.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            content.addAttribute(.paragraphStyle, value: first, range: NSIntersectionRange(opening, full))
        }

        switch block {
        case .heading(let level, let source):
            let content = inline(source, color: NSColor(level == 6 ? palette.mutedForeground : palette.foreground),
                                 size: ChatMarkdownBlock.headingSize(level), weight: .semibold)
            layOut(content, first: paragraph(above: above), rest: paragraph(above: 0))
            return Piece(block: block, text: content, parts: [.init(line: 0, cell: 0, range: NSRange(location: 0, length: content.length))])
        case .list(let ordered, let start, let items):
            let content = NSMutableAttributedString()
            var parts: [Part] = []
            let markerFont = style.typography.interfaceNSFont(size: T3Type.body)
            for (offset, item) in items.enumerated() {
                if offset > 0 { content.append(newline(after: content)) }
                // The marker sits in a column 20 wide, a number against its right edge and a bullet in its middle,
                // and the item's text starts 4 or 2 past the column.
                let indent = CGFloat(item.depth) * 20
                let textStart = indent + 20 + (ordered ? 4 : 2)
                let marker = ordered ? ChatMarkdownBlock.orderedMarker(start + offset, depth: item.depth)
                    : ChatMarkdownBlock.bullet(depth: item.depth)
                let line = NSMutableAttributedString(string: "\t" + marker + "\t",
                                                     attributes: [.font: markerFont, .foregroundColor: body])
                let text = inline(item.text, color: body)
                parts.append(.init(line: offset, cell: 0,
                                   range: NSRange(location: content.length + 1, length: marker.utf16.count)))
                parts.append(.init(line: offset, cell: 1,
                                   range: NSRange(location: content.length + line.length, length: text.length)))
                line.append(text)
                // Items are 4 apart, between the half line spacings under one and over the next.
                layOut(line, first: paragraph(above: offset == 0 ? above : 4) {
                    $0.tabStops = [NSTextTab(textAlignment: ordered ? .right : .center, location: indent + (ordered ? 20 : 10)),
                                   NSTextTab(textAlignment: .left, location: textStart)]
                    $0.headIndent = textStart
                }, rest: paragraph(above: 0) {
                    $0.firstLineHeadIndent = textStart
                    $0.headIndent = textStart
                })
                content.append(line)
            }
            return Piece(block: block, text: content, parts: parts)
        case .paragraph(let source):
            let content = inline(source, color: body)
            layOut(content, first: paragraph(above: above), rest: paragraph(above: 0))
            return Piece(block: block, text: content, parts: [.init(line: 0, cell: 0, range: NSRange(location: 0, length: content.length))])
        case .visualization, .code, .quote, .rule, .table:
            // `merges` keeps these out of a run.
            return Piece(block: block, text: NSAttributedString(), parts: [])
        }
    }

    /// The newline that ends `text`'s last paragraph, in that paragraph's attributes.
    static func newline(after text: NSAttributedString) -> NSAttributedString {
        NSAttributedString(string: "\n", attributes: text.length > 0 ? text.attributes(at: text.length - 1, effectiveRange: nil) : [:])
    }
}

/// The text view of a run of prose blocks in a reply.
struct TranscriptProseText: NSViewRepresentable {
    let blocks: [ChatMarkdownBlock]
    /// The place of the run's first block in the reply, which the selection document counts blocks from.
    let firstBlock: Int
    let emphasis: Double

    @Environment(\.transcriptSelectionRow) private var row
    @Environment(\.t3Typography) private var typography
    @Environment(\.t3Themes) private var themes
    @Environment(\.colorScheme) private var colorScheme
    /// The thread's folder, which a file path in the text is read against (ChatFileLink).
    @Environment(\.chatVisualizationDirectory) private var directory

    final class View: TranscriptRunView {
        private var style: TranscriptProse.Style?
        private var pieces: [TranscriptProse.Piece] = []
        /// Where each piece's text starts in the storage.
        private var starts: [Int] = []
        /// The size the text takes at each width SwiftUI has proposed since the text last changed.
        private var sizes: [CGFloat: CGSize] = [:]
        private var measuring = false

        /// Shows `blocks`, rewriting the text from the first block that differs from the ones shown. A streamed
        /// reply grows at its end, so each chunk rewrites its last block and TextKit lays out from there.
        fileprivate func show(_ blocks: [ChatMarkdownBlock], style: TranscriptProse.Style) {
            guard let storage = textStorage else { return }
            var kept = 0
            if self.style == style {
                while kept < min(pieces.count, blocks.count), pieces[kept].block == blocks[kept] { kept += 1 }
                if kept == pieces.count, kept == blocks.count { return }
            }
            let from = kept == 0 ? 0 : starts[kept - 1] + pieces[kept - 1].text.length
            let replacement = NSMutableAttributedString()
            var next = Array(pieces[..<kept])
            var nextStarts = Array(starts[..<kept])
            for index in kept..<blocks.count {
                let piece = TranscriptProse.piece(for: blocks[index], after: index > 0 ? blocks[index - 1] : nil, style: style)
                if let previous = next.last { replacement.append(TranscriptProse.newline(after: previous.text)) }
                nextStarts.append(from + replacement.length)
                replacement.append(piece.text)
                next.append(piece)
            }
            storage.replaceCharacters(in: NSRange(location: from, length: storage.length - from), with: replacement)
            pieces = next
            starts = nextStarts
            self.style = style
            sizes.removeAll(keepingCapacity: true)
            textChanged(trackPullRequests: style.linkifies)
        }

        fileprivate func configure(row: TranscriptSelectionRow?, firstBlock: Int) {
            let index = row?.index ?? 0
            owner = row?.owner
            start = .init(row: index, block: firstBlock)
            segments = zip(pieces, starts).enumerated().flatMap { offset, piece in
                piece.0.parts.map { part in
                    TranscriptRunSegment(start: .init(row: index, block: firstBlock + offset, line: part.line, cell: part.cell),
                                         range: NSRange(location: piece.1 + part.range.location, length: part.range.length))
                }
            }
            owner?.register(self)
        }

        /// The text's size at the proposed width, from the layout the view draws with: the text is laid out once
        /// for the width SwiftUI settles on.
        fileprivate func fittingSize(for proposal: ProposedViewSize) -> CGSize {
            guard let layoutManager, let textContainer, let width = proposal.width, width.isFinite, width >= 1 else {
                return measuredSize(for: proposal)
            }
            if let size = sizes[width] { return size }
            measuring = true
            defer { measuring = false }
            lay(at: width)
            layoutManager.ensureLayout(for: textContainer)
            let used = layoutManager.usedRect(for: textContainer)
            let size = CGSize(width: min(width, ceil(used.width)), height: ceil(used.height))
            // A live resize proposes a new width at every step.
            if sizes.count >= 4 { sizes.removeAll(keepingCapacity: true) }
            sizes[width] = size
            return size
        }

        /// The frame is as wide as the text's longest line. The text stays laid out for the width that gave the
        /// frame its size, so being placed does not lay it out again. The text view also sets its own frame while
        /// TextKit lays the text out for a measurement, and that frame says nothing about the width.
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            guard !measuring else { return }
            if let measured = sizes.first(where: {
                abs($0.value.width - newSize.width) < 0.5 && abs($0.value.height - newSize.height) < 0.5
            }) {
                lay(at: measured.key)
            }
        }

        private func lay(at width: CGFloat) {
            guard let textContainer, textContainer.size.width != width else { return }
            textContainer.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        }
    }

    func makeNSView(context: Context) -> View {
        // TextKit 1 from the start: a text view made with a frame alone starts on TextKit 2 and converts itself the
        // first time the selection asks for its layout manager.
        let view = View(usingTextLayoutManager: false)
        // The view sets the container's width to the one it measures at.
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.allowsUndo = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.usesFindBar = false
        view.usesFindPanel = false
        view.usesRuler = false
        view.importsGraphics = false
        view.textContainerInset = .zero
        view.linkTextAttributes = [:]
        return view
    }

    func updateNSView(_ view: View, context: Context) {
        view.show(blocks, style: .init(typography: typography, themes: themes, colorScheme: colorScheme, emphasis: emphasis,
                                       linkifies: row != nil, directory: directory))
        view.configure(row: row, firstBlock: firstBlock)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: View, context: Context) -> CGSize? {
        nsView.fittingSize(for: proposal)
    }
}

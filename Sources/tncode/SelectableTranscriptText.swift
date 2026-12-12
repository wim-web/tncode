import SwiftUI

/// Text the pointer can select, drawn by a text view. Every row of a lazy stack shows its selectable text with this
/// and not with SwiftUI's `Text(...).textSelection(.enabled)`: that one lays an AppKit text field over the text and
/// invalidates the field's size on every update, the lazy stack lays its rows out again and updates them in reply,
/// and the two keep each other going for as long as the row is near the screen, with the main thread busy throughout.
struct SelectableTranscriptText: NSViewRepresentable {
    let text: AttributedString
    let color: Color
    var size = T3Type.body
    var weight = Font.Weight.regular
    var spacing: CGFloat = 0
    var code = false
    /// The monospaced family at `size`, where `code` takes the code size from Settings.
    var monospaced = false
    var line = 0
    var cell = 0
    var offset = 0

    @Environment(\.transcriptSelectionRow) private var row
    @Environment(\.transcriptBlock) private var block
    @Environment(\.t3Typography) private var typography
    @Environment(\.t3Themes) private var themes
    @Environment(\.colorScheme) private var colorScheme
    /// The thread's folder, which a file path in the text is read against (ChatFileLink).
    @Environment(\.chatVisualizationDirectory) private var directory

    init(_ text: AttributedString, color: Color, size: CGFloat = T3Type.body, weight: Font.Weight = .regular,
         spacing: CGFloat = 0, code: Bool = false, monospaced: Bool = false,
         line: Int = 0, cell: Int = 0, offset: Int = 0) {
        self.text = text
        self.color = color
        self.size = size
        self.weight = weight
        self.spacing = spacing
        self.code = code
        self.monospaced = monospaced
        self.line = line
        self.cell = cell
        self.offset = offset
    }

    fileprivate struct RenderInput: Equatable {
        // Selection offsets use UTF-16. NSString distinguishes canonically equivalent spellings.
        let characters: NSString
        let runs: AttributedString.Runs
        let color: Color
        let size: CGFloat
        let weight: Font.Weight
        let spacing: CGFloat
        let code: Bool
        let monospaced: Bool
        let linkifiesPullRequests: Bool
        let directory: String?
        let typography: T3Typography
        let themes: T3ThemeChoice
        let colorScheme: ColorScheme
    }

    final class View: TranscriptRunView {
        fileprivate var rendered: RenderInput?

        fileprivate func recycleForPool() {
            rendered = nil
            resetForReuse()
        }
    }

    /// Reused text views avoid per-row `NSTextView` / TextKit allocation when scrolling or switching threads.
    @MainActor private static var viewPool: [View] = []
    private static let maxPoolSize = 256

    func makeNSView(context: Context) -> View {
        while let reused = Self.viewPool.popLast() {
            if reused.superview == nil { return reused }
        }
        // TextKit 1 from the start, as inline code's boxes are drawn from its layout manager: a text view made with a
        // frame alone starts on TextKit 2 and converts itself the first time something asks for its layout manager.
        let view = View(usingTextLayoutManager: false)
        view.prepareToShowText()
        return view
    }

    static func dismantleNSView(_ view: View, coordinator: ()) {
        view.recycleForPool()
        if Self.viewPool.count < Self.maxPoolSize {
            Self.viewPool.append(view)
        }
    }

    func updateNSView(_ view: View, context: Context) {
        // TextKit resolves fonts in its storage after assignment.
        let input = RenderInput(characters: String(text.characters[...]) as NSString, runs: text.runs, color: color,
                                size: size, weight: weight, spacing: spacing, code: code, monospaced: monospaced,
                                linkifiesPullRequests: row != nil && !code, directory: directory, typography: typography,
                                themes: themes, colorScheme: colorScheme)
        if view.rendered != input {
            view.rendered = input
            view.setText(styledText(linkifiesPullRequests: input.linkifiesPullRequests), trackPullRequests: row != nil)
        }
        view.configure(row: row, block: block, line: line, cell: cell, offset: offset)
    }

    private func styledText(linkifiesPullRequests: Bool) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = spacing
        let content = Self.styled(text, color: NSColor(color), size: size, weight: weight, code: code, monospaced: monospaced,
                                  linkifies: linkifiesPullRequests, directory: directory, typography: typography,
                                  palette: T3Palette(colorScheme, themes))
        content.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: content.length))
        TranscriptInlineCode.indent(content)
        return content
    }

    /// `text` in the transcript's fonts and colours, without a paragraph style: the characters are the text's own,
    /// so an offset into one is an offset into the other.
    static func styled(_ text: AttributedString, color: NSColor, size: CGFloat = T3Type.body, weight: Font.Weight = .regular,
                       code: Bool = false, monospaced: Bool = false, linkifies: Bool, directory: String?,
                       typography: T3Typography, palette: T3Palette) -> NSMutableAttributedString {
        let content = NSMutableAttributedString(attributedString: NSAttributedString(text))
        if linkifies {
            PullRequestChatLink.addMissingLinks(to: content)
            ChatFileLink.addMissingLinks(to: content, directory: directory)
        }
        let full = NSRange(location: 0, length: content.length)
        let font = code ? typography.codeNSFont
            : monospaced ? typography.monospacedNSFont(size: size, weight: weight)
            : typography.interfaceNSFont(size: size, weight: weight)
        content.addAttributes([.foregroundColor: color, .font: font], range: full)
        // A run's own colour, such as a highlighted token's in a code block, stands over the text's.
        for run in text.runs {
            guard let tint = run.foregroundColor else { continue }
            content.addAttribute(.foregroundColor, value: NSColor(tint), range: NSRange(run.range, in: text))
        }
        content.enumerateAttribute(.link, in: full) { value, range, _ in
            if value != nil { content.addAttribute(.foregroundColor, value: NSColor(palette.link), range: range) }
        }
        var codeRanges: [NSRange] = []
        content.enumerateAttribute(.inlinePresentationIntent, in: full) { value, range, _ in
            guard let number = value as? NSNumber else { return }
            let intent = InlinePresentationIntent(rawValue: number.uintValue)
            let face = intent.contains(.stronglyEmphasized) ? .bold : weight
            var font = typography.interfaceNSFont(size: size, weight: face)
            if intent.contains(.code) {
                font = typography.monospacedNSFont(size: (size * 0.85).rounded(.toNearestOrEven), weight: face)
                codeRanges.append(range)
            }
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            if intent.contains(.strikethrough) {
                content.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            }
            content.addAttribute(.font, value: font, range: range)
        }
        TranscriptInlineCode.mark(codeRanges, in: content, palette: palette)
        // The fonts above stand for the intents. A text storage resolves an intent left in it into a font of its
        // own, Menlo for code, and sets it over the fallback font it has just found for the characters the font
        // lacks: Japanese in inline code would then have no glyphs and no width.
        content.removeAttribute(.inlinePresentationIntent, range: full)
        return content
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: View, context: Context) -> CGSize? {
        nsView.measuredSize(for: proposal)
    }
}

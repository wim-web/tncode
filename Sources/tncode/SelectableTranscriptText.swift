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

    @Environment(\.transcriptSelectionRow) private var row
    @Environment(\.transcriptBlock) private var block
    @Environment(\.t3Typography) private var typography
    @Environment(\.t3Themes) private var themes
    @Environment(\.colorScheme) private var colorScheme

    init(_ text: AttributedString, color: Color, size: CGFloat = T3Type.body, weight: Font.Weight = .regular,
         spacing: CGFloat = 0, code: Bool = false, monospaced: Bool = false, line: Int = 0, cell: Int = 0) {
        self.text = text
        self.color = color
        self.size = size
        self.weight = weight
        self.spacing = spacing
        self.code = code
        self.monospaced = monospaced
        self.line = line
        self.cell = cell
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
        let typography: T3Typography
        let themes: T3ThemeChoice
        let colorScheme: ColorScheme
    }

    final class View: TranscriptRunView {
        fileprivate var rendered: RenderInput?
    }

    func makeNSView(context: Context) -> View {
        DiagnosticActivity.shared.count("SelectableTranscriptText.makeNSView")
        let view = View()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.linkTextAttributes = [:]
        return view
    }

    func updateNSView(_ view: View, context: Context) {
        DiagnosticActivity.shared.count("SelectableTranscriptText.updateNSView")
        // TextKit resolves fonts and Markdown intents in its storage after assignment.
        let input = RenderInput(characters: String(text.characters[...]) as NSString, runs: text.runs, color: color,
                                size: size, weight: weight, spacing: spacing, code: code, monospaced: monospaced,
                                linkifiesPullRequests: row != nil && !code, typography: typography,
                                themes: themes, colorScheme: colorScheme)
        if view.rendered != input {
            view.rendered = input
            view.setText(styledText(linkifiesPullRequests: input.linkifiesPullRequests), trackPullRequests: row != nil)
        }
        view.configure(row: row, block: block, line: line, cell: cell)
    }

    private func styledText(linkifiesPullRequests: Bool) -> NSAttributedString {
        let palette = T3Palette(colorScheme, themes)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = spacing
        let content = NSMutableAttributedString(attributedString: NSAttributedString(text))
        if linkifiesPullRequests { PullRequestChatLink.addMissingLinks(to: content) }
        let full = NSRange(location: 0, length: content.length)
        let font = code ? typography.codeNSFont
            : monospaced ? typography.monospacedNSFont(size: size, weight: weight)
            : typography.interfaceNSFont(size: size, weight: weight)
        content.addAttributes([.paragraphStyle: paragraph, .foregroundColor: NSColor(color), .font: font], range: full)
        content.enumerateAttribute(.link, in: full) { value, range, _ in
            if value != nil { content.addAttribute(.foregroundColor, value: NSColor(palette.link), range: range) }
        }
        content.enumerateAttribute(.inlinePresentationIntent, in: full) { value, range, _ in
            guard let number = value as? NSNumber else { return }
            let intent = InlinePresentationIntent(rawValue: number.uintValue)
            let face = intent.contains(.stronglyEmphasized) ? .bold : weight
            var font = typography.interfaceNSFont(size: size, weight: face)
            if intent.contains(.code) {
                font = typography.monospacedNSFont(size: (size * 0.85).rounded(.toNearestOrEven), weight: face)
                content.addAttribute(.backgroundColor, value: NSColor(palette.inlineCodeBackground), range: range)
            }
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            if intent.contains(.strikethrough) {
                content.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            }
            content.addAttribute(.font, value: font, range: range)
        }
        return content
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: View, context: Context) -> CGSize? {
        DiagnosticActivity.shared.count("SelectableTranscriptText.sizeThatFits")
        return nsView.measuredSize(for: proposal)
    }
}

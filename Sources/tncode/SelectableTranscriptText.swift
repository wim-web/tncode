import SwiftUI

struct SelectableTranscriptText: NSViewRepresentable {
    let text: AttributedString
    let color: Color
    var size = T3Type.body
    var weight = Font.Weight.regular
    var spacing: CGFloat = 0
    var code = false
    var line = 0
    var cell = 0

    @Environment(\.transcriptSelectionRow) private var row
    @Environment(\.transcriptBlock) private var block
    @Environment(\.t3Typography) private var typography
    @Environment(\.t3Themes) private var themes
    @Environment(\.colorScheme) private var colorScheme

    init(_ text: AttributedString, color: Color, size: CGFloat = T3Type.body, weight: Font.Weight = .regular,
         spacing: CGFloat = 0, code: Bool = false, line: Int = 0, cell: Int = 0) {
        self.text = text
        self.color = color
        self.size = size
        self.weight = weight
        self.spacing = spacing
        self.code = code
        self.line = line
        self.cell = cell
    }

    func makeNSView(context: Context) -> TranscriptRunView {
        let view = TranscriptRunView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.linkTextAttributes = [:]
        return view
    }

    func updateNSView(_ view: TranscriptRunView, context: Context) {
        let palette = T3Palette(colorScheme, themes)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = spacing
        let content = NSMutableAttributedString(attributedString: NSAttributedString(text))
        let full = NSRange(location: 0, length: content.length)
        content.addAttributes([.paragraphStyle: paragraph, .foregroundColor: NSColor(color),
                               .font: code ? typography.codeNSFont : typography.interfaceNSFont(size: size, weight: weight)],
                              range: full)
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
        if view.textStorage?.isEqual(to: content) != true { view.textStorage?.setAttributedString(content) }
        view.configure(row: row, block: block, line: line, cell: cell)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TranscriptRunView, context: Context) -> CGSize? {
        nsView.measuredSize(for: proposal)
    }
}

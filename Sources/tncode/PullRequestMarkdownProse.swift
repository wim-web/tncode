import SwiftUI

struct PullRequestMarkdownProse: NSViewRepresentable {
    struct Paragraph: Equatable {
        let text: AttributedString
        let level: Int?
        let marker: String?
        let listDepth: Int
        let inList: Bool
        let gap: CGFloat

        init?(_ block: PullRequestMarkdownBlock, gap: CGFloat) {
            guard block.task == nil, block.quoteDepth == 0 else { return nil }
            switch block.kind {
            case .paragraph(let text):
                self.text = text
                level = nil
            case .heading(let level, let text):
                self.text = text
                self.level = level
            default:
                return nil
            }
            if text.runs.contains(where: { $0.imageURL != nil || $0[PullRequestMarkdownVideoAttribute.self] != nil }) {
                return nil
            }
            marker = block.marker
            listDepth = block.listDepth
            inList = block.listID != nil
            self.gap = gap
        }

        var inset: CGFloat { level == nil ? T3Type.bodyLineSpacing / 2 : 0 }
        var size: CGFloat { level.map(ChatMarkdownBlock.headingSize) ?? T3Type.body }
        var lineSpacing: CGFloat { level == nil ? T3Type.bodyLineSpacing : size * 0.1 }
    }

    let paragraphs: [Paragraph]

    fileprivate struct Input: Equatable {
        let paragraphs: [Paragraph]
        let typography: T3Typography
        let themes: T3ThemeChoice
        let scheme: ColorScheme
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        fileprivate var input: Input?
        var openURL: OpenURLAction?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, let openURL else { return false }
            openURL(url)
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TranscriptRunView {
        let view = TranscriptRunView(usingTextLayoutManager: false)
        view.prepareToShowText()
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: TranscriptRunView, context: Context) {
        let env = context.environment
        context.coordinator.openURL = env.openURL
        let input = Input(paragraphs: paragraphs, typography: env.t3Typography, themes: env.t3Themes, scheme: env.colorScheme)
        guard input != context.coordinator.input else { return }
        context.coordinator.input = input
        view.setText(rendered(typography: input.typography, palette: T3Palette(input.scheme, input.themes)),
                     trackPullRequests: false)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: TranscriptRunView, context: Context) -> CGSize? {
        nsView.measuredSize(for: proposal)
    }

    private func rendered(typography: T3Typography, palette: T3Palette) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let scale = typography.scale
        let foreground = NSColor(palette.foreground)
        var previous: Paragraph?
        for paragraph in paragraphs {
            let line = NSMutableAttributedString()
            let style = NSMutableParagraphStyle()
            style.lineSpacing = paragraph.lineSpacing * scale
            style.headerLevel = paragraph.level ?? 0
            let indent = CGFloat(paragraph.listDepth) * 20 * scale
            style.headIndent = indent + (paragraph.inList ? 20 * scale : 0)
            style.firstLineHeadIndent = style.headIndent

            if let marker = paragraph.marker {
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: typography.interfaceNSFont(size: T3Type.body), .foregroundColor: foreground
                ]
                let label: String
                if marker == "•" {
                    label = ChatMarkdownBlock.bullet(depth: paragraph.listDepth)
                    style.firstLineHeadIndent = indent
                } else {
                    label = marker
                    let width = (marker as NSString).size(withAttributes: attributes).width + 5 * scale
                    style.headIndent = indent + max(20 * scale, width)
                    style.firstLineHeadIndent = style.headIndent - width
                }
                style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
                line.append(NSAttributedString(string: label + "\t", attributes: attributes))
            }
            let base = typography.interfaceNSFont(size: paragraph.size, weight: paragraph.level == nil ? .regular : .semibold)
            for run in paragraph.text.runs {
                let intent = run.inlinePresentationIntent ?? []
                var font = intent.contains(.code) ? typography.codeNSFont : base
                if intent.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
                if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
                var attributes: [NSAttributedString.Key: Any] = [
                    .font: font, .foregroundColor: paragraph.level == 6 ? NSColor(palette.mutedForeground) : foreground
                ]
                if intent.contains(.code) { attributes[.backgroundColor] = NSColor(palette.inlineCodeBackground) }
                if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if let link = run.link {
                    attributes[.link] = link
                    attributes[.foregroundColor] = NSColor(palette.link)
                    attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                }
                line.append(NSAttributedString(string: String(paragraph.text[run.range].characters), attributes: attributes))
            }

            if let previous {
                result.append(TranscriptProse.newline(after: result))
                style.paragraphSpacingBefore = (paragraph.gap + previous.inset + paragraph.inset - previous.lineSpacing) * scale
            }
            let full = NSRange(location: 0, length: line.length)
            line.addAttribute(.paragraphStyle, value: style, range: full)
            let opening = (line.string as NSString).paragraphRange(for: NSRange(location: 0, length: 0))
            if opening.length < line.length {
                let rest = NSMutableParagraphStyle()
                rest.setParagraphStyle(style)
                rest.paragraphSpacingBefore = 0
                rest.firstLineHeadIndent = rest.headIndent
                line.addAttribute(.paragraphStyle, value: rest, range: NSRange(location: opening.length, length: line.length - opening.length))
            }
            result.append(line)
            previous = paragraph
        }
        return result
    }
}

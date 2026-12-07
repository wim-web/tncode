import AppKit

@MainActor
enum ComposerMentionText {
    /// The editor treats a mention as one character. Its cell keeps the original Markdown for saving and copying.
    static func formatted(_ source: String, font: NSFont, textColor: NSColor, linkColor: NSColor) -> NSAttributedString? {
        let links = ComposerThreadMention.links(in: source)
        guard !links.isEmpty else { return nil }
        let text = NSMutableAttributedString(string: source)
        for link in links.reversed() {
            let attachment = NSTextAttachment()
            attachment.attachmentCell = Cell(source: String(source[link.range]), title: link.title, font: font, color: linkColor)
            text.replaceCharacters(in: NSRange(link.range, in: source), with: NSAttributedString(attachment: attachment))
        }
        text.addAttributes([.font: font, .foregroundColor: textColor], range: NSRange(location: 0, length: text.length))
        return text
    }

    static func source(from text: NSAttributedString, in range: NSRange? = nil) -> String {
        let string = text.string as NSString
        var source = ""
        text.enumerateAttribute(.attachment, in: range ?? NSRange(location: 0, length: text.length)) { value, range, _ in
            if let attachment = value as? NSTextAttachment, let cell = attachment.attachmentCell as? Cell {
                source += cell.source
            } else {
                source += string.substring(with: range)
            }
        }
        return source
    }

    private final class Cell: NSTextAttachmentCell {
        let source: String
        private let baseline: CGFloat

        init(source: String, title: String, font: NSFont, color: NSColor) {
            self.source = source
            baseline = font.descender
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            let label = NSAttributedString(string: title.components(separatedBy: .newlines).joined(separator: " "),
                                           attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
            let size = NSSize(width: min(ceil(label.size().width), 240), height: ceil(font.ascender - font.descender))
            let image = NSImage(size: size, flipped: false) { rect in
                label.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                return true
            }
            image.accessibilityDescription = title
            super.init(imageCell: image)
        }

        required init(coder: NSCoder) { fatalError() }

        override func wantsToTrackMouse() -> Bool { false }

        override func cellBaselineOffset() -> NSPoint { NSPoint(x: 0, y: baseline) }
    }
}

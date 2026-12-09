import SwiftUI

extension NSAttributedString.Key {
    /// The fill of the box under inline code (`TranscriptInlineCode`).
    static let inlineCodeFill = NSAttributedString.Key("tncode.inlineCodeFill")
    /// The hairline around that box.
    static let inlineCodeBorder = NSAttributedString.Key("tncode.inlineCodeBorder")
}

/// Inline code in transcript text: the monospaced face on a rounded box with a hairline border and room on each side,
/// as a web page draws `code` outside a code block.
///
/// TextKit 1 draws `.backgroundColor` as a flat rectangle flush with the glyphs, and paints it to the end of the line
/// from a newline that carries it. The text view draws the box itself instead (`draw(in:dirtyRect:)`), and kerning
/// makes the room for its sides: after the code's last character and after the character before the code. Where the
/// code starts a paragraph or follows a tab, nothing before it can be kerned, so `indent(_:)` moves the paragraph's
/// first line or the tab stop.
enum TranscriptInlineCode {
    /// Between the code and the box's sides.
    static let padding: CGFloat = 3
    /// Between the box and the text beside it.
    static let margin: CGFloat = 1
    /// Between the code's ascender or descender and the box's top or bottom.
    static let verticalPadding: CGFloat = 1.5
    static let cornerRadius: CGFloat = 4

    private static let tab = unichar(0x09)

    /// Marks `ranges` of `text` as inline code and kerns the room for each box's sides.
    static func mark(_ ranges: [NSRange], in text: NSMutableAttributedString, palette: T3Palette) {
        guard !ranges.isEmpty else { return }
        let fill = NSColor(palette.inlineCodeBackground)
        let border = NSColor(palette.inlineCodeBorder)
        for range in ranges where range.length > 0 {
            text.addAttributes([.inlineCodeFill: fill, .inlineCodeBorder: border], range: range)
        }
        let string = text.string as NSString
        // Runs next to each other, such as code partly in bold, share one box.
        for span in spans(in: text) {
            kern(text, at: NSMaxRange(span) - 1)
            if span.location > 0, !endsRoom(string.character(at: span.location - 1)) {
                kern(text, at: span.location - 1)
            }
        }
    }

    /// Makes room for the box of code that starts a paragraph, by moving the paragraph's first line, or that follows
    /// a tab, by moving the tab stop the code starts at. Call it once the text has its paragraph styles.
    static func indent(_ text: NSMutableAttributedString) {
        let string = text.string as NSString
        for span in spans(in: text) {
            let paragraph = string.paragraphRange(for: NSRange(location: span.location, length: 0))
            let style = text.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? NSParagraphStyle
            guard let moved = (style ?? .default).mutableCopy() as? NSMutableParagraphStyle else { continue }
            if span.location == paragraph.location {
                moved.firstLineHeadIndent += padding
            } else if string.character(at: span.location - 1) == tab {
                // The code starts at the stop of the tab before it: the paragraph's first tab goes to its first stop.
                let before = string.substring(with: NSRange(location: paragraph.location,
                                                            length: span.location - paragraph.location))
                let tabs = before.utf16.filter { $0 == tab }.count
                var stops: [NSTextTab] = moved.tabStops
                guard tabs <= stops.count, stops[tabs - 1].alignment == .left else { continue }
                let stop = stops[tabs - 1]
                stops[tabs - 1] = NSTextTab(textAlignment: .left, location: stop.location + padding, options: stop.options)
                moved.tabStops = stops
            } else {
                continue
            }
            text.addAttribute(.paragraphStyle, value: moved.copy(), range: paragraph)
        }
    }

    /// The room `indent(_:)` makes before code at the start of `text`.
    static func leadingRoom(_ text: NSAttributedString) -> CGFloat {
        text.length > 0 && text.attribute(.inlineCodeFill, at: 0, effectiveRange: nil) != nil ? padding : 0
    }

    struct Box: Equatable {
        let rect: NSRect
        let fill: NSColor
        let border: NSColor?
    }

    /// The boxes of the code in `characters` of the text `layout` lays out, one for each line the code is on, in the
    /// container's coordinates. A box is as tall as the code's font, whatever the height of its line.
    static func boxes(in layout: NSLayoutManager, container: NSTextContainer, characters: NSRange) -> [Box] {
        guard let storage = layout.textStorage, storage.length > 0 else { return [] }
        let string = storage.string as NSString
        let whole = NSRange(location: 0, length: storage.length)
        let limit = NSIntersectionRange(characters, whole)
        guard limit.length > 0 else { return [] }
        var boxes: [Box] = []
        storage.enumerateAttribute(.inlineCodeFill, in: limit) { value, range, _ in
            guard let fill = value as? NSColor else { return }
            // The whole of the code, which can start or end outside `characters`.
            var span = range
            _ = storage.attribute(.inlineCodeFill, at: range.location, longestEffectiveRange: &span, in: whole)
            let border = storage.attribute(.inlineCodeBorder, at: span.location, effectiveRange: nil) as? NSColor
            let font = storage.attribute(.font, at: span.location, effectiveRange: nil) as? NSFont
            let glyphs = layout.glyphRange(forCharacterRange: span, actualCharacterRange: nil)
            guard glyphs.length > 0 else { return }
            let startsParagraph = span.location == 0 || startsLine(after: string.character(at: span.location - 1))
            layout.enumerateLineFragments(forGlyphRange: glyphs) { line, _, lineContainer, lineGlyphs, _ in
                guard lineContainer === container else { return }
                let piece = NSIntersectionRange(lineGlyphs, glyphs)
                guard piece.length > 0 else { return }
                let bounds = layout.boundingRect(forGlyphRange: piece, in: container)
                var minX = bounds.minX
                var maxX = bounds.maxX
                // The box opens into the room before the code: the kerning of the character before it on the line,
                // or the indent of a paragraph that starts with it. Code wrapped to the start of a line has neither,
                // and its box starts at the code, as the part of a box on the next line does.
                if piece.location == glyphs.location, piece.location > lineGlyphs.location || startsParagraph {
                    minX -= padding
                }
                // The box closes the padding past the code's last glyph. Its kerning holds the padding and the margin
                // after the box, and the line can space it further from a following Japanese character, which would
                // widen the box on that side alone.
                if NSMaxRange(piece) == NSMaxRange(glyphs) {
                    maxX = end(of: piece, in: layout, container: container, line: line) + padding
                }
                let baseline = line.minY + layout.location(forGlyphAt: piece.location).y
                let ascender = font?.ascender ?? bounds.height
                let descender = font?.descender ?? 0
                let rect = NSRect(x: minX, y: baseline - ascender - verticalPadding, width: max(0, maxX - minX),
                                  height: ascender - descender + verticalPadding * 2)
                boxes.append(Box(rect: rect, fill: fill, border: border))
            }
        }
        return boxes
    }

    /// Draws the boxes under the code `view` shows in `dirtyRect`. The view draws its text over them.
    @MainActor
    static func draw(in view: NSTextView, dirtyRect: NSRect) {
        // A view on TextKit 2 would move itself to TextKit 1 when asked for its layout manager.
        guard view.textLayoutManager == nil, (view.textStorage?.length ?? 0) > 0,
              let layout = view.layoutManager, let container = view.textContainer else { return }
        let origin = view.textContainerOrigin
        let glyphs = layout.glyphRange(forBoundingRect: dirtyRect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        guard glyphs.length > 0 else { return }
        let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        for box in boxes(in: layout, container: container, characters: characters) {
            let rect = box.rect.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
            box.fill.setFill()
            path.fill()
            if let border = box.border {
                border.setStroke()
                path.lineWidth = 1
                path.stroke()
            }
        }
    }

    /// Where the last glyph of `piece` ends without the space the line adds after it, in the container's coordinates.
    private static func end(of piece: NSRange, in layout: NSLayoutManager, container: NSTextContainer,
                            line: NSRect) -> CGFloat {
        var glyph = NSMaxRange(piece) - 1
        // The second half of a surrogate pair, and the like, is a null glyph with no width.
        while glyph > piece.location, layout.propertyForGlyph(at: glyph).contains(.null) { glyph -= 1 }
        let x = line.minX + layout.location(forGlyphAt: glyph).x
        let character = layout.characterIndexForGlyph(at: glyph)
        guard let font = layout.textStorage?.attribute(.font, at: character, effectiveRange: nil) as? NSFont else {
            // Without a font to measure it by, the glyph ends where its kerning starts.
            return layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).maxX
                - padding - margin
        }
        return x + font.advancement(forCGGlyph: layout.cgGlyph(at: glyph)).width
    }

    private static func spans(in text: NSAttributedString) -> [NSRange] {
        var spans: [NSRange] = []
        text.enumerateAttribute(.inlineCodeFill, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if value != nil { spans.append(range) }
        }
        return spans
    }

    /// Adds the room for a box's side after the character at `index`.
    private static func kern(_ text: NSMutableAttributedString, at index: Int) {
        let character = (text.string as NSString).rangeOfComposedCharacterSequence(at: index)
        let kern = (text.attribute(.kern, at: character.location, effectiveRange: nil) as? NSNumber)?.doubleValue ?? 0
        text.addAttribute(.kern, value: kern + padding + margin, range: character)
    }

    /// Whether a line starts after `character`.
    private static func startsLine(after character: unichar) -> Bool {
        [0x0A, 0x0D, 0x0B, 0x0C, 0x85, 0x2028, 0x2029].contains(character)
    }

    /// Whether kerning `character` leaves no room before the code after it: the code starts a line after it, or a
    /// tab stop places the code.
    private static func endsRoom(_ character: unichar) -> Bool {
        character == tab || startsLine(after: character)
    }
}

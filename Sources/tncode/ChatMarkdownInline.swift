import SwiftUI

struct ChatMarkdownInlinePart {
    enum Content {
        case text(AttributedString)
        case image(ChatMarkdownImageReference, alt: AttributedString)
    }

    let offset: Int
    let content: Content

    var image: ChatMarkdownImageReference? {
        if case .image(let reference, _) = content { return reference }
        return nil
    }

    static func parts(in source: String) -> [Self] {
        // Source positions keep adjacent images with the same destination in distinct runs.
        guard source.contains("!["),
              let value = try? AttributedString(markdown: source, options: .init(
                interpretedSyntax: .inlineOnlyPreservingWhitespace, appliesSourcePositionAttributes: true
              )) else {
            return [.init(offset: 0, content: .text(ChatMarkdownBlock.inline(source)))]
        }
        var parts: [Self] = []
        var start = value.startIndex
        var offset = 0
        let sourceBytes = Array(source.utf8)
        let positions = PullRequestMarkdownSource(source)

        func appendText(upTo end: AttributedString.Index) {
            guard start != end else { return }
            var text = AttributedString(value[start..<end])
            text.markdownSourcePosition = nil
            parts.append(.init(offset: offset, content: .text(text)))
            offset += String(text.characters).utf16.count
        }

        func linkedImage(for run: AttributedString.Runs.Run) -> URL? {
            guard run.link != nil, let position = run.markdownSourcePosition,
                  let start = positions.offset(line: position.startLine, column: position.startColumn),
                  let end = positions.offset(line: position.endLine, column: position.endColumn),
                  start <= end else { return nil }
            return PullRequestMarkdownBlock.linkedImage(in: sourceBytes[start...end], wholeLabel: true)
        }

        for run in value.runs {
            guard let url = run.imageURL ?? linkedImage(for: run) else { continue }
            appendText(upTo: run.range.lowerBound)
            var alt = AttributedString(value[run.range])
            alt.imageURL = nil
            alt.markdownSourcePosition = nil
            let label = String(alt.characters)
            let length = label.utf16.count
            if run.markdownSourcePosition == nil, label.allSatisfy({ $0 == "\u{FFFC}" }) {
                // Foundation substitutes one object-replacement character per empty alt.
                let reference = ChatMarkdownImageReference(destination: url, alt: "", link: run.link)
                for position in offset..<offset + length {
                    parts.append(.init(offset: position, content: .image(reference, alt: AttributedString())))
                }
            } else {
                let reference = ChatMarkdownImageReference(destination: url, alt: label, link: run.link)
                parts.append(.init(offset: offset, content: .image(reference, alt: alt)))
            }
            offset += length
            start = run.range.upperBound
        }
        appendText(upTo: value.endIndex)
        return parts
    }
}

struct ChatMarkdownInlineView: View {
    let text: String
    let color: Color
    var size = T3Type.body
    var weight = Font.Weight.regular
    var spacing: CGFloat = 0
    var line = 0
    var cell = 0

    var body: some View {
        let parts = ChatMarkdownInlinePart.parts(in: text)
        if parts.count == 1, case .text(let value) = parts[0].content {
            selectable(value, offset: 0)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(parts.indices, id: \.self) { index in
                    let part = parts[index]
                    switch part.content {
                    case .text(let value):
                        selectable(value, offset: part.offset)
                    case .image(let reference, let alt):
                        ChatMarkdownImagePreview(reference: reference,
                                                 altText: alt.characters.isEmpty ? nil : selectable(alt, offset: part.offset))
                    }
                }
            }
        }
    }

    private func selectable(_ value: AttributedString, offset: Int) -> SelectableTranscriptText {
        SelectableTranscriptText(value, color: color, size: size, weight: weight, spacing: spacing,
                                 line: line, cell: cell, offset: offset)
    }
}

import Foundation

struct PullRequestMarkdownDisclosures {
    struct Detail {
        let opening: Range<Int>
        let closing: Range<Int>
        let summary: String?
        let expanded: Bool
    }

    private enum Tag {
        case open(range: Range<Int>, summary: String?, expanded: Bool)
        case close(Range<Int>)

        var range: Range<Int> {
            switch self {
            case .open(let range, _, _), .close(let range): range
            }
        }
    }

    enum Boundary {
        case open(Detail)
        case close
    }

    let markdown: AttributedString
    let positions: PullRequestMarkdownSource
    let boundaries: [Int: Boundary]

    private static let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .full, appliesSourcePositionAttributes: true
    )

    init(source: String) throws {
        func parse(_ text: String) throws -> AttributedString {
            try AttributedString(markdown: text, options: Self.options)
        }

        let initial = try parse(source)
        guard source.range(of: "<details", options: .caseInsensitive) != nil else {
            markdown = initial
            positions = PullRequestMarkdownSource(source)
            boundaries = [:]
            return
        }

        var bytes = Array(source.utf8)
        var parsed = initial
        var tags: [Tag] = []
        // Each pass exposes Markdown that Foundation treated as part of an HTML block.
        for _ in 0..<16 {
            let found = Self.tags(in: parsed, source: String(decoding: bytes, as: UTF8.self))
            guard !found.isEmpty else { break }
            for tag in found { Self.mask(tag.range, in: &bytes) }
            tags += found
            parsed = try parse(String(decoding: bytes, as: UTF8.self))
        }

        var stack: [Tag] = []
        var pairs: [Detail] = []
        for tag in tags.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            switch tag {
            case .open:
                stack.append(tag)
            case .close(let closing):
                guard case .open(let opening, let summary, let expanded) = stack.popLast() else { continue }
                pairs.append(Detail(opening: opening, closing: closing, summary: summary, expanded: expanded))
            }
        }

        if let unmatched = stack.first {
            pairs.removeAll { $0.opening.lowerBound > unmatched.range.lowerBound }
        }
        if tags.count == pairs.count * 2 {
            markdown = parsed
        } else if pairs.isEmpty {
            markdown = initial
        } else {
            bytes = Array(source.utf8)
            for pair in pairs {
                Self.mask(pair.opening, in: &bytes)
                Self.mask(pair.closing, in: &bytes)
            }
            markdown = try parse(String(decoding: bytes, as: UTF8.self))
        }
        positions = PullRequestMarkdownSource(pairs.isEmpty ? source : String(decoding: bytes, as: UTF8.self))
        boundaries = Dictionary(uniqueKeysWithValues: pairs.flatMap {
            [($0.opening.lowerBound + 2, .open($0)), ($0.closing.lowerBound + 2, .close)]
        })
    }

    private static func tags(in markdown: AttributedString, source: String) -> [Tag] {
        let positions = PullRequestMarkdownSource(source)
        return markdown.runs.compactMap { run in
            let intent = run.inlinePresentationIntent ?? []
            guard intent.contains(.blockHTML) || intent.contains(.inlineHTML),
                  let position = run.markdownSourcePosition,
                  let index = positions.offset(line: position.startLine, column: position.startColumn),
                  let utf8Index = source.utf8.index(source.utf8.startIndex, offsetBy: index,
                                                   limitedBy: source.utf8.endIndex),
                  let start = String.Index(utf8Index, within: source) else { return nil }
            let text = source[start...]
            if let close = text.prefixMatch(of: #/(?i:[ \t]{0,3}<\/details[ \t]*>)/#) {
                return .close(index..<(index + close.0.utf8.count))
            }
            guard intent.contains(.blockHTML),
                  let open = text.prefixMatch(of: #/(?i:[ \t]{0,3}<details([ \t]+open)?[ \t]*>)/#) else { return nil }
            let rest = text[open.range.upperBound...]
            let summary = rest.prefixMatch(of: #/(?i:\s*<summary[ \t]*>)([^\r\n]*?)(?i:<\/summary[ \t]*>)/#)
            let length = open.0.utf8.count + (summary?.0.utf8.count ?? 0)
            return .open(range: index..<(index + length), summary: summary.map { String($0.1) },
                         expanded: open.1 != nil)
        }
    }

    private static func mask(_ range: Range<Int>, in bytes: inout [UInt8]) {
        // A paragraph at a known byte offset orders the disclosure around unpositioned Markdown runs.
        for offset in range where bytes[offset] != 10 && bytes[offset] != 13 {
            bytes[offset] = 10
        }
        bytes[range.lowerBound + 2] = UInt8(ascii: "X")
    }
}

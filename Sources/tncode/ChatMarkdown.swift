import SwiftUI

/// Block-level Markdown for assistant replies: paragraphs, headings, lists, fenced code, quotes, rules and tables.
/// Inline syntax inside each block uses Foundation's Markdown parser.
enum ChatMarkdownBlock: Equatable {
    case visualization(ChatVisualization)
    case paragraph(String)
    case heading(level: Int, text: String)
    case list(ordered: Bool, start: Int, items: [ListItem])
    /// `closed` is false for a fence the reply has not ended yet.
    case code(language: String?, text: String, closed: Bool = true)
    case quote(String)
    case rule
    case table(header: [String], rows: [[String]])

    struct ListItem: Equatable {
        var text: String
        var depth: Int
        var task: Bool?
    }

    static func parse(_ source: String) -> [ChatMarkdownBlock] {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        let visualizations = Dictionary(ChatVisualization.references(in: source), uniquingKeysWith: { first, _ in first })
        var blocks: [ChatMarkdownBlock] = []
        var paragraph: [String] = []
        var index = 0

        func flushParagraph() {
            let text = paragraph.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { blocks.append(.paragraph(text)) }
            paragraph.removeAll()
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let reference = visualizations[index] {
                flushParagraph()
                blocks.append(.visualization(reference))
                index += 1
                continue
            }
            if paragraph.isEmpty, !trimmed.isEmpty, Self.indentedCode(line) != nil {
                var code: [String] = []
                while index < lines.count {
                    if let content = Self.indentedCode(lines[index]) {
                        code.append(content)
                    } else if lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                        code.append("")
                    } else {
                        break
                    }
                    index += 1
                }
                while code.last == "" { code.removeLast() }
                blocks.append(.code(language: nil, text: code.joined(separator: "\n")))
                continue
            }
            if let fence = Self.fence(trimmed) {
                flushParagraph()
                let language = String(trimmed.dropFirst(fence.count)).trimmingCharacters(in: .whitespaces)
                var code: [String] = []
                var closed = false
                index += 1
                while index < lines.count {
                    let closing = lines[index].trimmingCharacters(in: .whitespaces)
                    if closing.hasPrefix(fence), closing.dropFirst(fence.count).allSatisfy({ $0 == fence.first }) {
                        closed = true
                        break
                    }
                    code.append(lines[index])
                    index += 1
                }
                index += 1
                blocks.append(.code(language: language.isEmpty ? nil : language, text: code.joined(separator: "\n"),
                                    closed: closed))
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }
            if let heading = Self.heading(trimmed) {
                flushParagraph()
                blocks.append(heading)
                index += 1
                continue
            }
            if Self.isRule(trimmed) {
                flushParagraph()
                blocks.append(.rule)
                index += 1
                continue
            }
            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quoted: [String] = []
                while index < lines.count {
                    let current = lines[index].trimmingCharacters(in: .whitespaces)
                    guard current.hasPrefix(">") else { break }
                    quoted.append(String(current.dropFirst()).trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                blocks.append(.quote(quoted.joined(separator: "\n")))
                continue
            }
            if trimmed.hasPrefix("|"), index + 1 < lines.count, Self.isTableDivider(lines[index + 1]) {
                flushParagraph()
                let header = Self.cells(trimmed)
                var rows: [[String]] = []
                index += 2
                while index < lines.count {
                    let current = lines[index].trimmingCharacters(in: .whitespaces)
                    guard current.hasPrefix("|") else { break }
                    rows.append(Self.cells(current))
                    index += 1
                }
                blocks.append(.table(header: header, rows: rows))
                continue
            }
            if let first = Self.listMarker(line) {
                flushParagraph()
                var items: [ListItem] = []
                let baseIndent = first.indent
                while index < lines.count {
                    let current = lines[index]
                    if let marker = Self.listMarker(current), marker.ordered == first.ordered || marker.indent > baseIndent {
                        var text = marker.text
                        var task: Bool?
                        if text.hasPrefix("[ ] ") { task = false; text.removeFirst(4) }
                        else if text.lowercased().hasPrefix("[x] ") { task = true; text.removeFirst(4) }
                        items.append(.init(text: text, depth: max(0, (marker.indent - baseIndent) / 2), task: task))
                        index += 1
                    } else if !current.trimmingCharacters(in: .whitespaces).isEmpty,
                              current.hasPrefix("  ") || current.hasPrefix("\t"), !items.isEmpty,
                              Self.listMarker(current) == nil {
                        items[items.count - 1].text += "\n" + current.trimmingCharacters(in: .whitespaces)
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.list(ordered: first.ordered, start: first.number, items: items))
                continue
            }
            paragraph.append(line)
            index += 1
        }
        flushParagraph()
        return blocks
    }

    private static func fence(_ line: String) -> String? {
        guard let marker = line.first, marker == "`" || marker == "~" else { return nil }
        let fence = line.prefix { $0 == marker }
        return fence.count >= 3 ? String(fence) : nil
    }

    private static func indentedCode(_ line: String) -> String? {
        var columns = 0
        for index in line.indices {
            switch line[index] {
            case " ": columns += 1
            case "\t": columns = 4
            default: return nil
            }
            if columns == 4 { return String(line[line.index(after: index)...]) }
        }
        return nil
    }

    private static func heading(_ line: String) -> ChatMarkdownBlock? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return .heading(level: hashes, text: line.dropFirst(hashes + 1).trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func isTableDivider(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("|"), trimmed.contains("-") else { return false }
        return trimmed.allSatisfy { "|-: ".contains($0) }
    }

    private static func cells(_ line: String) -> [String] {
        var row = line.trimmingCharacters(in: .whitespaces)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|") { row.removeLast() }
        return row.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private struct Marker: Equatable {
        let indent: Int
        let ordered: Bool
        let number: Int
        let text: String
    }

    private static func listMarker(_ line: String) -> Marker? {
        let indent = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let body = line.drop { $0 == " " || $0 == "\t" }
        if let bullet = body.first, "-*+".contains(bullet), body.dropFirst().first == " " {
            return Marker(indent: indent, ordered: false, number: 1, text: String(body.dropFirst(2)))
        }
        let digits = body.prefix { $0.isNumber }
        guard !digits.isEmpty, digits.count <= 9 else { return nil }
        let rest = body.dropFirst(digits.count)
        guard let dot = rest.first, dot == "." || dot == ")", rest.dropFirst().first == " " else { return nil }
        return Marker(indent: indent, ordered: true, number: Int(digits) ?? 1, text: String(rest.dropFirst(2)))
    }
}

extension ChatMarkdownBlock {
    static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    static func imageReferences(in text: String, includingLocalLinks: Bool = false) -> [ChatMarkdownImageReference] {
        guard text.contains(includingLocalLinks ? "[" : "![") else { return [] }
        func localImage(_ url: URL) -> ChatMarkdownImageReference? {
            let reference = ChatMarkdownImageReference(destination: url, alt: "", link: nil)
            guard case .workspace(let path)? = reference.source,
                  let format = WorkspaceMediaFormat(fileName: path), format != .pdf else { return nil }
            return reference
        }
        return parse(text).flatMap { block -> [String] in
            switch block {
            case .paragraph(let text), .heading(_, let text), .quote(let text): [text]
            case .list(_, _, let items): items.map(\.text)
            case .table(let header, let rows): header + rows.flatMap { $0 }
            case .code, .rule, .visualization: []
            }
        }.flatMap { text in
            let parts = ChatMarkdownInlinePart.parts(in: text)
            guard includingLocalLinks else { return parts.compactMap(\.image) }
            return parts.flatMap { part -> [ChatMarkdownImageReference] in
                switch part.content {
                case .image(let image, _):
                    guard let linked = image.link.flatMap(localImage) else { return [image] }
                    return [image, linked]
                case .text(let value):
                    return value.runs.compactMap { $0.link.flatMap(localImage) }
                }
            }
        }
    }

    static func bullet(depth: Int) -> String { ["•", "◦", "▪"][min(depth, 2)] }

    static func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: 20
        case 2: 18
        case 3: 16
        default: T3Type.body
        }
    }

    static func orderedMarker(_ number: Int, depth: Int) -> String {
        switch depth {
        case 0: return "\(number)."
        case 1:
            let scalar = UnicodeScalar(UInt8(96 + min(max(number, 1), 26)))
            return "\(Character(scalar))."
        default:
            let numerals = ["i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x"]
            return (number >= 1 && number <= numerals.count ? numerals[number - 1] : "\(number)") + "."
        }
    }

    func selectionParts(row: Int, block: Int) -> [TranscriptSelectionPart] {
        func part(_ text: String, line: Int = 0, cell: Int = 0, separator: String = "\n\n") -> TranscriptSelectionPart {
            .init(start: .init(row: row, block: block, line: line, cell: cell), separator: separator, text: text)
        }
        func rendered(_ text: String) -> String { String(Self.inline(text).characters) }
        switch self {
        case .visualization(let reference):
            return [part(reference.label)]
        case .paragraph(let text), .heading(_, let text), .quote(let text):
            return [part(rendered(text))]
        case .code(_, let text, _):
            return [part(text)]
        case .rule:
            return []
        case .list(let ordered, let start, let items):
            return items.enumerated().flatMap { line, item in
                let marker = item.task.map { $0 ? "☑" : "☐" } ??
                    (ordered ? Self.orderedMarker(start + line, depth: item.depth) : Self.bullet(depth: item.depth))
                return [part(marker, line: line, separator: line == 0 ? "\n\n" : "\n"),
                        part(rendered(item.text), line: line, cell: 1, separator: " ")]
            }
        case .table(let header, let rows):
            return ([header] + rows).enumerated().flatMap { line, cells in
                cells.enumerated().map { cell, text in
                    part(rendered(text), line: line, cell: cell, separator: cell > 0 ? "\t" : line > 0 ? "\n" : "\n\n")
                }
            }
        }
    }
}

struct ChatMarkdownView: View {
    let text: String
    /// Assistant prose is foreground at 90%; user text uses the full foreground.
    var emphasis: Double = 0.9

    var body: some View {
        let blocks = ChatMarkdownBlock.parse(text)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Self.runs(in: blocks), id: \.lowerBound) { run in
                let first = run.lowerBound
                let top = first == 0 ? 0 : Self.gap(blocks[first - 1], blocks[first])
                // A streamed reply grows at its end, so the runs and blocks before the last keep what they built.
                if TranscriptProse.merges(blocks[first]) {
                    ChatMarkdownProse(blocks: Array(blocks[run]), firstBlock: first, emphasis: emphasis)
                        .equatable()
                        .padding(.top, top)
                } else {
                    ChatMarkdownBlockView(block: blocks[first], emphasis: emphasis)
                        .equatable()
                        .environment(\.transcriptBlock, first)
                        .padding(.top, top)
                }
            }
        }
        // No `.textSelection(.enabled)`: every block draws its text with SelectableTranscriptText,
        // TranscriptProseText or TranscriptTableText, and the first says why.
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The blocks in the groups the reply shows them in: each stretch of paragraphs, headings and lists that
    /// `TranscriptProse` can hold is one text, and every other block stands alone.
    static func runs(in blocks: [ChatMarkdownBlock]) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var index = 0
        while index < blocks.count {
            var end = index + 1
            if TranscriptProse.merges(blocks[index]) {
                while end < blocks.count, TranscriptProse.merges(blocks[end]) { end += 1 }
            }
            runs.append(index..<end)
            index = end
        }
        return runs
    }

    /// CSS block margins collapse to the larger of the neighbours' margins.
    static func gap(_ previous: ChatMarkdownBlock, _ next: ChatMarkdownBlock) -> CGFloat {
        func top(_ block: ChatMarkdownBlock) -> CGFloat {
            switch block {
            case .heading: 20
            case .rule: 0
            default: 10.4
            }
        }
        func bottom(_ block: ChatMarkdownBlock) -> CGFloat {
            switch block {
            case .heading: 8
            case .rule: 0
            default: 10.4
            }
        }
        return max(bottom(previous), top(next))
    }
}

/// A run of prose blocks as one text, built again only when a block or the emphasis changes. Its text view reads
/// the palette and type from its own environment.
private struct ChatMarkdownProse: View, Equatable {
    let blocks: [ChatMarkdownBlock]
    let firstBlock: Int
    let emphasis: Double
    @Environment(\.t3Typography) private var typography

    var body: some View {
        TranscriptProseText(blocks: blocks, firstBlock: firstBlock, emphasis: emphasis)
            .padding(.top, TranscriptProse.inset(blocks.first, typography))
            .padding(.bottom, TranscriptProse.inset(blocks.last, typography))
            .fixedSize(horizontal: false, vertical: true)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.blocks == rhs.blocks && lhs.firstBlock == rhs.firstBlock && lhs.emphasis == rhs.emphasis
    }
}

/// One block of a reply, built again only when the block or its emphasis changes. The palette and type come from
/// its own environment, which updates it on its own.
private struct ChatMarkdownBlockView: View, Equatable {
    let block: ChatMarkdownBlock
    let emphasis: Double
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.t3Typography) private var typography

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    var body: some View { view(for: block) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.block == rhs.block && lhs.emphasis == rhs.emphasis }

    @ViewBuilder
    private func view(for block: ChatMarkdownBlock) -> some View {
        switch block {
        case .visualization(let reference):
            VStack(alignment: .leading, spacing: 4) {
                SelectableTranscriptText(AttributedString(reference.label), color: palette.foreground)
                ChatVisualizationPreview(reference: reference)
            }
        case .paragraph(let text):
            inline(text)
        case .heading(let level, let text):
            ChatMarkdownInlineView(text: text, color: level == 6 ? palette.mutedForeground : palette.foreground,
                                   size: ChatMarkdownBlock.headingSize(level), weight: .semibold,
                                   spacing: ChatMarkdownBlock.headingSize(level) * 0.1 * typography.scale)
                .fixedSize(horizontal: false, vertical: true)
        case .list(let ordered, let start, let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { offset, item in
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        Group {
                            if let task = item.task {
                                Image(systemName: task ? "checkmark.square.fill" : "square")
                                    .t3Font(size: 12)
                            } else if ordered {
                                SelectableTranscriptText(AttributedString(ChatMarkdownBlock.orderedMarker(start + offset, depth: item.depth)),
                                                             color: palette.foreground.opacity(emphasis), line: offset)
                            } else {
                                SelectableTranscriptText(AttributedString(ChatMarkdownBlock.bullet(depth: item.depth)),
                                                             color: palette.foreground.opacity(emphasis), line: offset)
                            }
                        }
                        .t3Font(size: T3Type.body)
                        .foregroundStyle(palette.foreground.opacity(emphasis))
                        .frame(width: 20, alignment: ordered ? .trailing : .center)
                        .padding(.trailing, ordered ? 4 : 2)
                        inline(item.text, line: offset, cell: 1)
                    }
                    .padding(.leading, CGFloat(item.depth) * 20)
                }
            }
        case .code(let language, let text, let closed):
            ChatCodeBlock(language: language, code: text, closed: closed, palette: palette)
        case .quote(let text):
            inline(text)
                .padding(.leading, 12.8)
                .overlay(alignment: .leading) {
                    Rectangle().fill(palette.foreground.opacity(emphasis * 0.35)).frame(width: 2)
                }
        case .rule:
            Rectangle().fill(palette.isDark ? palette.mutedForeground : palette.foreground).frame(height: 1)
        case .table(let header, let rows):
            ChatMarkdownTable(header: header, rows: rows, palette: palette, emphasis: emphasis)
        }
    }

    /// 14/22.75: CSS half-leading appears above the first and below the last line.
    private func inline(_ text: String, line: Int = 0, cell: Int = 0) -> some View {
        let spacing = typography.bodyLineSpacing
        return ChatMarkdownInlineView(text: text, color: palette.foreground.opacity(emphasis),
                                     spacing: spacing, line: line, cell: cell)
            .padding(.vertical, spacing / 2)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct ChatCodeBlock: View {
    let language: String?
    let code: String
    let closed: Bool
    let palette: T3Palette
    @Environment(\.t3Typography) private var typography
    @Environment(\.runChatCommand) private var runCommand
    @State private var copied = false
    @State private var wraps = true
    @State private var highlight = PullRequestMarkdownSyntax.Cache()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                Text(language ?? "text")
                    .t3Font(size: 11, design: .monospaced)
                    .foregroundStyle(palette.foreground.opacity(0.72))
                Spacer(minLength: 0)
                // MarkdownCodeBlock.tsx: the tooltip and label name what a press does next.
                let wrapLabel = wraps ? "Disable line wrap" : "Wrap lines"
                Button { wraps.toggle() } label: {
                    Image(systemName: "arrow.turn.down.left").t3Font(size: 11)
                }
                .buttonStyle(T3IconButtonStyle(size: 24, active: wraps))
                .help(Text(localized: wrapLabel))
                .accessibilityLabel(Text(localized: wrapLabel))
                .accessibilityAddTraits(wraps ? .isSelected : [])
                // MarkdownCodeBlock.tsx: a finished one-line shell fence runs in the thread's terminal.
                if let runCommand, let command = ChatCommand.runnable(language: language, code: code, closed: closed) {
                    Button { runCommand(command) } label: {
                        Image(systemName: "play").t3Font(size: 11)
                    }
                    .buttonStyle(T3IconButtonStyle(size: 24))
                    .help(Text(localized: "Run in terminal"))
                    .accessibilityLabel(Text(localized: "Run in terminal"))
                    .accessibilityIdentifier("run-code-in-terminal")
                }
                let copyLabel = copied ? "Copied" : "Copy code"
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc").t3Font(size: 11)
                }
                .buttonStyle(T3IconButtonStyle(size: 24, foreground: copied ? palette.primary : nil))
                .help(Text(localized: copyLabel))
                .accessibilityLabel(Text(localized: copyLabel))
                .task(id: copied) {
                    guard copied else { return }
                    try? await Task.sleep(for: .seconds(1.2))
                    copied = false
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.top, 6)
            Group {
                if wraps {
                    codeText.fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        codeText.fixedSize(horizontal: true, vertical: true)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.codeBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.codeBorder) }
    }

    /// The code size in a `leading-snug` (1.375) line box; SF Mono's own line is 15.5 at 13pt.
    private var codeText: some View {
        SelectableTranscriptText(highlight.value(for: code, language: language, palette: palette), color: palette.foreground,
                                 spacing: CGFloat(typography.codeSize) * (1.375 - 15.5 / 13), code: true)
            .padding(.horizontal, 14.4)
            .padding(.top, 6)
            .padding(.bottom, 12.8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ChatMarkdownTable: View {
    let header: [String]
    let rows: [[String]]
    let palette: T3Palette
    let emphasis: Double

    var body: some View {
        CappedWidth {
            ScrollView(.horizontal, showsIndicators: false) {
                if TranscriptTable.merges(header: header, rows: rows) {
                    TranscriptTableText(header: header, rows: rows, emphasis: emphasis)
                } else {
                    ChatMarkdownTableGrid(header: header, rows: rows, palette: palette, emphasis: emphasis)
                }
            }
        }
    }
}

/// A table with a view for every cell, which a cell with an image needs. `TranscriptTableText` shows every other
/// table as one text at the same places.
private struct ChatMarkdownTableGrid: View {
    let header: [String]
    let rows: [[String]]
    let palette: T3Palette
    let emphasis: Double

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(header.enumerated()), id: \.offset) { index, cell in
                    ChatMarkdownInlineView(text: cell, color: palette.foreground.opacity(emphasis),
                                           weight: .semibold, cell: index)
                        .fixedSize()
                        .padding(.leading, index == 0 ? 0 : 12)
                        .padding(.trailing, index == header.count - 1 ? 0 : 12)
                        .padding(.vertical, 8.8)
                }
            }
            separator
            ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { index, cell in
                        ChatMarkdownInlineView(text: cell, color: palette.foreground.opacity(emphasis),
                                               line: rowIndex + 1, cell: index)
                            .fixedSize()
                            .padding(.leading, index == 0 ? 0 : 12)
                            .padding(.trailing, index == row.count - 1 ? 0 : 12)
                            .padding(.vertical, 7.2)
                    }
                }
                separator
            }
        }
        .foregroundStyle(palette.foreground.opacity(emphasis))
    }

    private var separator: some View {
        Rectangle().fill(palette.border.opacity(0.6)).frame(height: 1).gridCellUnsizedAxes(.horizontal)
    }
}

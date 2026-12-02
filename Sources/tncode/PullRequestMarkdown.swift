import SwiftUI

struct PullRequestMarkdown: View {
    let text: String
    let baseURL: URL
    @Environment(\.t3Typography) private var typography
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    @Environment(\.openWorkspaceContentLink) private var openWorkspaceContentLink

    var body: some View {
        let blocks = PullRequestMarkdownBlock.parse(text, baseURL: baseURL)
        let openLink = openWorkspaceContentLink
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let marker = block.marker {
                        Text(verbatim: marker).t3Font(.callout).foregroundStyle(.secondary)
                    }
                    content(block.kind)
                }
                .padding(.leading, CGFloat(block.listDepth) * 16)
                .padding(.leading, CGFloat(block.quoteDepth) * 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    if block.quoteDepth > 0 {
                        Rectangle().fill(.secondary.opacity(0.35)).frame(width: 2)
                            .padding(.leading, CGFloat(block.listDepth) * 16)
                    }
                }
            }
        }
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            openLink(url)
            return .handled
        })
    }

    @ViewBuilder
    private func content(_ kind: PullRequestMarkdownBlock.Kind) -> some View {
        switch kind {
        case .paragraph(let text):
            inline(text).t3BodyText()
        case .heading(let level, let text):
            inline(text)
                .t3Font(size: level == 1 ? 20 : level == 2 ? 17 : 14, weight: .semibold)
                .accessibilityAddTraits(.isHeader)
        case .code(let language, let code):
            let palette = T3Palette(colorScheme, themes)
            VStack(alignment: .leading, spacing: 4) {
                if let language {
                    Text(verbatim: language).t3Font(.caption).foregroundStyle(.secondary)
                }
                ScrollView(.horizontal) {
                    Text(verbatim: code).t3CodeFont().fixedSize(horizontal: true, vertical: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.codeBackground, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.codeBorder) }
        case .rule:
            Divider()
        case .table(let columns, let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                        GridRow {
                            ForEach(columns.indices, id: \.self) { column in
                                inline(row.cells[column] ?? AttributedString())
                                    .t3Font(.callout, weight: row.isHeader ? .semibold : .regular)
                                    .frame(maxWidth: 320, alignment: Alignment(horizontal: alignment(columns[column]), vertical: .center))
                                    .fixedSize(horizontal: false, vertical: true)
                                    .gridColumnAlignment(alignment(columns[column]))
                            }
                        }
                    }
                }
                .padding(.vertical, 3)
            }
        }
    }

    private func alignment(_ column: PresentationIntent.TableColumn.Alignment) -> HorizontalAlignment {
        switch column {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        @unknown default: .leading
        }
    }

    private func inline(_ value: AttributedString) -> Text {
        var styled = value
        for run in value.runs {
            if run.inlinePresentationIntent?.contains(.code) == true {
                styled[run.range].font = typography.codeFont()
            }
            if run.inlinePresentationIntent?.contains(.strikethrough) == true {
                styled[run.range].strikethroughStyle = .single
            }
        }
        return Text(styled)
    }
}

struct PullRequestMarkdownBlock {
    enum Kind {
        case paragraph(AttributedString)
        case heading(Int, AttributedString)
        case code(String?, String)
        case rule
        case table([PresentationIntent.TableColumn.Alignment], [TableRow])
    }

    struct TableRow {
        let isHeader: Bool
        var cells: [Int: AttributedString] = [:]
    }

    let kind: Kind
    let marker: String?
    let listDepth: Int
    let quoteDepth: Int

    static func parse(_ source: String, baseURL: URL) -> [Self] {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full)
        guard let parsed = try? AttributedString(markdown: source, options: options) else {
            return [.init(kind: .paragraph(AttributedString(source)), marker: nil, listDepth: 0, quoteDepth: 0)]
        }

        typealias Part = (path: [PresentationIntent.IntentType], text: AttributedString)
        var parts: [Part] = []
        for run in parsed.runs {
            let path = run.presentationIntent?.components ?? []
            let raw = String(parsed[run.range].characters)
            let value: AttributedString
            if case .codeBlock = path.first?.kind {
                value = AttributedString(raw)
            } else {
                value = inlineRun(raw, intent: run.inlinePresentationIntent ?? [],
                                  link: run.link, image: run.imageURL, baseURL: baseURL)
            }
            if let last = parts.indices.last, parts[last].path == path {
                parts[last].text += value
            } else {
                parts.append((path, value))
            }
        }

        var blocks: [Self] = []
        var seenItems: Set<Int> = []
        var index = 0
        while index < parts.count {
            let (path, text) = parts[index]
            let lists = path.filter {
                switch $0.kind {
                case .orderedList, .unorderedList: true
                default: false
                }
            }
            let quoteDepth = path.filter { $0.kind == .blockQuote }.count
            var marker: String?
            var content = text
            if let item = path.first(where: { if case .listItem = $0.kind { true } else { false } }),
               case .listItem(let ordinal) = item.kind, seenItems.insert(item.identity).inserted {
                marker = lists.first?.kind == .orderedList ? "\(ordinal)." : "•"
                let prefix = String(content.characters.prefix(4)).lowercased()
                if prefix == "[ ] " || prefix == "[x] " {
                    marker = prefix == "[x] " ? "☑" : "☐"
                    content.removeSubrange(..<content.characters.index(content.startIndex, offsetBy: 4))
                }
            }
            let kind: Kind
            switch path.first?.kind {
            case .header(let level):
                kind = .heading(level, content)
            case .codeBlock(let language):
                let code = String(content.characters)
                kind = .code(language, code.hasSuffix("\n") ? String(code.dropLast()) : code)
            case .thematicBreak:
                kind = .rule
            case .tableCell:
                guard let table = path.first(where: { if case .table = $0.kind { true } else { false } }),
                      case .table(let columns) = table.kind else {
                    index += 1
                    continue
                }
                var rows: [TableRow] = []
                var previousRow: Int?
                while index < parts.count, parts[index].path.contains(table),
                      let cell = parts[index].path.first, case .tableCell(let column) = cell.kind {
                    let row = parts[index].path[1]
                    if row.identity != previousRow {
                        rows.append(TableRow(isHeader: row.kind == .tableHeaderRow))
                        previousRow = row.identity
                    }
                    rows[rows.count - 1].cells[column] = parts[index].text
                    index += 1
                }
                blocks.append(.init(kind: .table(columns.map(\.alignment), rows), marker: marker,
                                    listDepth: max(0, lists.count - 1), quoteDepth: quoteDepth))
                continue
            default:
                guard !content.characters.isEmpty || marker != nil else {
                    index += 1
                    continue
                }
                kind = .paragraph(content)
            }
            blocks.append(.init(kind: kind, marker: marker, listDepth: max(0, lists.count - 1), quoteDepth: quoteDepth))
            index += 1
        }
        return blocks
    }

    private static func inlineRun(
        _ raw: String, intent: InlinePresentationIntent, link: URL?, image: URL?, baseURL: URL
    ) -> AttributedString {
        if intent.contains(.blockHTML) { return AttributedString() }
        if intent.contains(.inlineHTML) {
            let breaks = ["<br>", "<br/>", "<br />"]
            return AttributedString(breaks.contains(raw.lowercased()) ? "\n" : "")
        }
        if intent.contains(.lineBreak) || intent.contains(.softBreak) { return AttributedString("\n") }

        var value = AttributedString(raw)
        value.inlinePresentationIntent = intent
        if let image {
            let alt = raw == "\u{FFFC}" ? "" : raw
            value = AttributedString(alt.isEmpty ? String(localized: "Image") : "▧ \(alt)")
            value.link = resolve(image, against: baseURL)
        } else if let link {
            value.link = resolve(link, against: baseURL)
        } else if !intent.contains(.code) {
            linkReferences(in: &value, baseURL: baseURL)
        }
        return value
    }

    private static func resolve(_ url: URL, against baseURL: URL) -> URL? {
        let source = url.relativeString
        let resolved: URL?
        if url.scheme == nil, !source.hasPrefix("/"), !source.hasPrefix("#"), !source.hasPrefix("?"),
           let reference = GitHubPullRequestReference(url: baseURL.absoluteString) {
            let root = URL(string: "https://\(reference.repository.cliName)/blob/HEAD/")
            resolved = URL(string: source, relativeTo: root)?.absoluteURL
        } else {
            resolved = URL(string: source, relativeTo: baseURL)?.absoluteURL
        }
        guard let resolved, let scheme = resolved.scheme?.lowercased(),
              resolved.user == nil, resolved.password == nil else { return nil }
        switch scheme {
        case "https", "http": return resolved.host == nil ? nil : resolved
        case "mailto": return resolved
        default: return nil
        }
    }

    private static func linkReferences(in value: inout AttributedString, baseURL: URL) {
        guard let reference = GitHubPullRequestReference(url: baseURL.absoluteString) else { return }
        let text = String(value.characters)
        for match in text.matches(of: #/(?:(?<owner>[a-zA-Z0-9_.-]+)\/(?<repo>[a-zA-Z0-9_.-]+))?#(?<number>[1-9][0-9]*)(?![\p{L}\p{N}_])/#) {
            if match.range.lowerBound > text.startIndex {
                let previous = text[text.index(before: match.range.lowerBound)]
                if previous.isLetter || previous.isNumber || "_./#-".contains(previous) { continue }
            }
            guard let range = Range(match.range, in: value) else { continue }
            let repository: GitHubRepository
            if let owner = match.owner, let name = match.repo {
                guard let named = GitHubRepository(owner: owner, name: name) else { continue }
                repository = named
            } else {
                repository = reference.repository
            }
            value[range].link = URL(string: "https://\(repository.cliName)/issues/\(match.number)")
        }
    }
}

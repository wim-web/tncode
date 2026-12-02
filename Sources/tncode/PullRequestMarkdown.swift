import SwiftUI

struct PullRequestMarkdown: View {
    let text: String
    let baseURL: URL
    var revision: PullRequestMarkdownRevision? = nil
    var reader: GitHubReader? = nil
    var onTaskChange: ((PullRequestMarkdownTask, Bool) -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    @Environment(\.openWorkspaceContentLink) private var openWorkspaceContentLink

    var body: some View {
        let blocks = PullRequestMarkdownBlock.parse(text, baseURL: baseURL, revision: revision)
        let openLink = openWorkspaceContentLink
        rows(blocks)
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                openLink(url)
                return .handled
            })
    }

    private func rows(_ blocks: [PullRequestMarkdownBlock]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let task = block.task {
                        Toggle(isOn: Binding(get: { task.isChecked }, set: { onTaskChange?(task, $0) })) {
                            block.taskLabel
                        }
                        .toggleStyle(.checkbox)
                        .labelsHidden()
                        .disabled(onTaskChange == nil)
                    } else if let marker = block.marker {
                        Text(verbatim: marker).t3Font(.callout).foregroundStyle(.secondary)
                    }
                    content(block.kind)
                }
                .padding(.leading, CGFloat(block.listDepth) * 16)
                .padding(.leading, CGFloat(block.quoteDepth) * 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    if block.quoteDepth > 0 {
                        Rectangle().fill((block.alert?.color ?? .secondary).opacity(0.45)).frame(width: 2)
                            .padding(.leading, CGFloat(block.listDepth) * 16)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func content(_ kind: PullRequestMarkdownBlock.Kind) -> some View {
        switch kind {
        case .paragraph(let text):
            PullRequestMarkdownInline(value: text, expandsImages: true, reader: reader).t3BodyText()
        case .heading(let level, let text):
            PullRequestMarkdownInline(value: text, reader: reader)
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
        case .alert(let alert):
            Label(alert.title, systemImage: alert.icon)
                .t3Font(.callout, weight: .semibold)
                .foregroundStyle(alert.color)
                .accessibilityAddTraits(.isHeader)
        case .disclosure(let detail, let summary, let blocks):
            PullRequestMarkdownDisclosureView(initiallyExpanded: detail.expanded) {
                AnyView(rows(blocks))
            } label: {
                if summary.characters.isEmpty {
                    Text("Details").t3Font(.callout, weight: .semibold)
                } else {
                    PullRequestMarkdownInline(value: summary).t3Font(.callout, weight: .semibold)
                }
            }
            .id(detail.opening.lowerBound)
        case .table(let columns, let rows):
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        if index > 0 { Divider().gridCellUnsizedAxes(.horizontal) }
                        GridRow {
                            ForEach(columns.indices, id: \.self) { column in
                                PullRequestMarkdownInline(value: row.cells[column] ?? AttributedString(), reader: reader)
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
}

private struct PullRequestMarkdownDisclosureView<Content: View, Label: View>: View {
    @State private var expanded: Bool
    let content: () -> Content
    let label: () -> Label

    init(initiallyExpanded: Bool, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder label: @escaping () -> Label) {
        _expanded = State(initialValue: initiallyExpanded)
        self.content = content
        self.label = label
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded, content: content, label: label)
    }
}

enum PullRequestMarkdownAlert: String {
    case note, tip, important, warning, caution

    var title: LocalizedStringKey {
        switch self {
        case .note: "Note"
        case .tip: "Tip"
        case .important: "Important"
        case .warning: "Warning"
        case .caution: "Caution"
        }
    }

    var icon: String {
        switch self {
        case .note: "info.circle"
        case .tip: "lightbulb"
        case .important: "exclamationmark.circle"
        case .warning: "exclamationmark.triangle"
        case .caution: "exclamationmark.octagon"
        }
    }

    var color: Color {
        switch self {
        case .note: .blue
        case .tip: .green
        case .important: .purple
        case .warning: .orange
        case .caution: .red
        }
    }
}

struct PullRequestMarkdownBlock {
    indirect enum Kind {
        case paragraph(AttributedString)
        case heading(Int, AttributedString)
        case code(String?, String)
        case rule
        case alert(PullRequestMarkdownAlert)
        case disclosure(PullRequestMarkdownDisclosures.Detail, AttributedString, [PullRequestMarkdownBlock])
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

    var task: PullRequestMarkdownTask? = nil
    var alert: PullRequestMarkdownAlert? = nil

    var taskLabel: Text {
        guard case .paragraph(let text) = kind, !text.characters.isEmpty else { return Text("Task") }
        return Text(verbatim: String(text.characters))
    }

    private struct Part {
        let path: [PresentationIntent.IntentType]
        let offset: Int?
        let startsWithPlainText: Bool
        let imageLink: URL?
        var text: AttributedString
    }

    static func parse(_ source: String, baseURL: URL, revision: PullRequestMarkdownRevision? = nil) -> [Self] {
        guard let document = try? PullRequestMarkdownDisclosures(source: source) else {
            return [.init(kind: .paragraph(AttributedString(source)), marker: nil, listDepth: 0, quoteDepth: 0)]
        }
        let parsed = document.markdown
        let bytes = Array(source.utf8)
        var parts: [Part] = []
        for run in parsed.runs {
            let path = run.presentationIntent?.components ?? []
            let raw = String(parsed[run.range].characters)
            let position = run.markdownSourcePosition
            let offset = position.flatMap { document.positions.offset(line: $0.startLine, column: $0.startColumn) }
            let intent = run.inlinePresentationIntent ?? []
            let startsWithPlainText = intent.isEmpty && run.link == nil && run.imageURL == nil
            let value: AttributedString
            let imageLink: URL?
            if case .codeBlock = path.first?.kind {
                value = AttributedString(raw)
                imageLink = nil
            } else {
                let original: ArraySlice<UInt8>
                if let position, let offset,
                   let end = document.positions.offset(line: position.endLine, column: position.endColumn),
                   offset <= end {
                    original = bytes[offset...end]
                } else {
                    original = []
                }
                let image = run.imageURL ?? (run.link == nil ? nil : linkedImage(in: original))
                value = inlineRun(raw, intent: intent, link: run.link, image: image, baseURL: baseURL,
                                  revision: revision, original: original)
                imageLink = image == nil ? run.link.flatMap(PullRequestMarkdownImage.webURL)
                    .flatMap { PullRequestMarkdownImage.isImageLink($0) ? $0 : nil } : nil
            }
            if let last = parts.indices.last, parts[last].path == path {
                parts[last].text += value
            } else {
                parts.append(Part(path: path, offset: offset, startsWithPlainText: startsWithPlainText,
                                  imageLink: imageLink, text: value))
            }
        }

        var blocks: [Self] = []
        var disclosures: [(detail: PullRequestMarkdownDisclosures.Detail, parent: [Self])] = []
        var seenQuotes: Set<Int> = []
        var alerts: [Int: PullRequestMarkdownAlert] = [:]
        var seenItems: Set<Int> = []
        var index = 0
        while index < parts.count {
            let part = parts[index]
            let path = part.path
            if let boundary = part.offset.flatMap({ document.boundaries[$0] }) {
                switch boundary {
                case .open(let detail):
                    disclosures.append((detail, blocks))
                    blocks = []
                case .close:
                    if let (detail, parent) = disclosures.popLast() {
                        let summary = detail.summary.map { Self.summary($0, baseURL: baseURL) } ?? AttributedString()
                        let disclosure = Self(kind: .disclosure(detail, summary, blocks), marker: nil,
                                              listDepth: 0, quoteDepth: 0)
                        blocks = parent
                        blocks.append(disclosure)
                    }
                }
                index += 1
                continue
            }
            let lists = path.filter {
                switch $0.kind {
                case .orderedList, .unorderedList: true
                default: false
                }
            }
            let quotes = path.filter { $0.kind == .blockQuote }
            let listDepth = max(0, lists.count - 1)
            let quoteDepth = quotes.count
            var marker: String?
            var task: PullRequestMarkdownTask?
            var content = part.text
            if let quote = quotes.first, seenQuotes.insert(quote.identity).inserted,
               path.first?.kind == .paragraph, part.startsWithPlainText,
               let offset = part.offset, let (alert, length) = alertMarker(in: content, source: bytes, offset: offset) {
                alerts[quote.identity] = alert
                blocks.append(Self(kind: .alert(alert), marker: nil,
                                   listDepth: listDepth, quoteDepth: quoteDepth, alert: alert))
                content.removeSubrange(..<content.characters.index(content.startIndex, offsetBy: length))
            }
            let alert = quotes.compactMap { alerts[$0.identity] }.first
            if let item = path.first(where: { if case .listItem = $0.kind { true } else { false } }),
               case .listItem(let ordinal) = item.kind, seenItems.insert(item.identity).inserted {
                marker = lists.first?.kind == .orderedList ? "\(ordinal)." : "•"
                if path.first?.kind == .paragraph, part.startsWithPlainText, let offset = part.offset,
                   let parsedTask = PullRequestMarkdownTask(source: bytes, offset: offset),
                   let prefix = String(content.characters).prefixMatch(of: #/\[[ xX]\][ \t]*/#) {
                    task = parsedTask
                    marker = parsedTask.isChecked ? "☑" : "☐"
                    content.removeSubrange(..<content.characters.index(content.startIndex, offsetBy: prefix.0.count))
                }
            }
            if path.first?.kind == .paragraph, content.runs.count == 1, let url = part.imageLink {
                content.imageURL = PullRequestMarkdownImage.fetchURL(for: url)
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
                blocks.append(Self(kind: .table(columns.map(\.alignment), rows), marker: marker,
                                   listDepth: listDepth, quoteDepth: quoteDepth, alert: alert))
                continue
            default:
                guard !content.characters.isEmpty || marker != nil else {
                    index += 1
                    continue
                }
                for (pieceIndex, piece) in paragraphPieces(content).enumerated() {
                    blocks.append(Self(kind: .paragraph(piece), marker: pieceIndex == 0 ? marker : nil,
                                       listDepth: listDepth, quoteDepth: quoteDepth,
                                       task: pieceIndex == 0 ? task : nil, alert: alert))
                }
                index += 1
                continue
            }
            blocks.append(Self(kind: kind, marker: marker, listDepth: listDepth,
                               quoteDepth: quoteDepth, task: task, alert: alert))
            index += 1
        }
        return blocks
    }

    private static func paragraphPieces(_ content: AttributedString) -> [AttributedString] {
        guard content.runs.contains(where: { $0.imageURL != nil }) else { return [content] }
        let lines = content.characters.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > 1 else { return [content] }

        var pieces: [AttributedString] = []
        var prose = AttributedString()
        for line in lines {
            let value = AttributedString(content[line.startIndex..<line.endIndex])
            let visible = value.runs.filter { !value[$0.range].characters.allSatisfy(\.isWhitespace) }
            if visible.count == 1, let image = visible.first, image.imageURL != nil {
                if !prose.characters.isEmpty {
                    pieces.append(prose)
                    prose = AttributedString()
                }
                pieces.append(AttributedString(value[image.range]))
            } else {
                if !prose.characters.isEmpty { prose += AttributedString("\n") }
                prose += value
            }
        }
        if !prose.characters.isEmpty { pieces.append(prose) }
        return pieces.isEmpty ? [content] : pieces
    }

    private static func summary(_ source: String, baseURL: URL) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let parsed = try? AttributedString(markdown: source, options: options) else { return AttributedString(source) }
        return parsed.runs.reduce(into: AttributedString()) { value, run in
            value += inlineRun(String(parsed[run.range].characters), intent: run.inlinePresentationIntent ?? [],
                               link: nil, image: nil, baseURL: baseURL, revision: nil)
        }
    }

    private static func alertMarker(
        in content: AttributedString, source: [UInt8], offset: Int
    ) -> (PullRequestMarkdownAlert, Int)? {
        guard let marker = String(content.characters).prefixMatch(of: #/\[!([a-zA-Z]+)\](?:[^\S\n]*\n|$)/#),
              let alert = PullRequestMarkdownAlert(rawValue: marker.1.lowercased()),
              source.dropFirst(offset).starts(with: "[!\(marker.1)]".utf8) else { return nil }
        return (alert, marker.0.count)
    }

    private static func linkedImage(in source: ArraySlice<UInt8>) -> URL? {
        guard source.starts(with: "![".utf8) else { return nil }
        let markup = String(decoding: source, as: UTF8.self)
        return (try? AttributedString(markdown: markup))?.runs.first?.imageURL
    }

    private static func inlineRun(
        _ raw: String, intent: InlinePresentationIntent, link: URL?, image: URL?,
        baseURL: URL, revision: PullRequestMarkdownRevision?, original: ArraySlice<UInt8> = []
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
            value = AttributedString(alt.isEmpty ? String(localized: "Image") : alt)
            let imageLink = PullRequestMarkdownImage.resolve(image, baseURL: baseURL, revision: revision)
            value.imageURL = imageLink.map(PullRequestMarkdownImage.fetchURL)
            value.link = link.flatMap { resolve($0, against: baseURL) }.flatMap(PullRequestMarkdownImage.webURL)
                ?? imageLink
        } else if let link {
            value.link = resolve(link, against: baseURL)
        } else if !intent.contains(.code) {
            linkReferences(in: &value, baseURL: baseURL, original: original)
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

    private static func escapedPunctuation(in original: ArraySlice<UInt8>, rendered: String) -> [Int] {
        guard original.contains(92) else { return [] }
        var decoded: [UInt8] = []
        var offsets: [Int] = []
        var bytes = original
        while let byte = bytes.popFirst() {
            if byte == 92, let next = bytes.first,
               (33...47).contains(next) || (58...64).contains(next) ||
               (91...96).contains(next) || (123...126).contains(next) {
                offsets.append(decoded.count)
                decoded.append(bytes.removeFirst())
            } else {
                decoded.append(byte)
            }
        }
        return rendered.utf8.elementsEqual(decoded) ? offsets : []
    }

    private static func linkReferences(
        in value: inout AttributedString, baseURL: URL, original: ArraySlice<UInt8>
    ) {
        guard let reference = GitHubPullRequestReference(url: baseURL.absoluteString) else { return }
        let text = String(value.characters)
        let escaped = escapedPunctuation(in: original, rendered: text)
        let intent = value.runs.first?.inlinePresentationIntent
        let repoName = reference.repository.slug.split(separator: "/")[1]
        let pattern = #/(?i)(?:^|[^\p{L}\p{N}_./\\#-])(?<candidate>(?:(?<issueRepo>[\w.-]+\/[\w.-]+|[\w-]+))?#(?<number>[1-9][0-9]*)|(?:(?<commitRepo>[\w.-]+\/[\w.-]+|[\w-]+)@)?(?<sha>[a-f0-9]{7,40})|@(?<mention>[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\/[a-z0-9][a-z0-9-]*)?))(?![\p{L}\p{N}_])/#
        func repository(_ qualifier: Substring?) -> GitHubRepository? {
            guard let qualifier else { return reference.repository }
            if !qualifier.contains("/") { return GitHubRepository(owner: qualifier, name: repoName) }
            return GitHubRepository(nameWithOwner: String(qualifier))
        }

        var result = AttributedString()
        var start = text.startIndex
        for match in text.matches(of: pattern) {
            let candidate = match.candidate
            let from = text.utf8.distance(from: text.utf8.startIndex, to: candidate.startIndex)
            let to = text.utf8.distance(from: text.utf8.startIndex, to: candidate.endIndex)
            guard !escaped.contains(where: { (from..<to).contains($0) }) else { continue }
            let path: String
            let label: String
            if let number = match.number, let repo = repository(match.issueRepo) {
                path = "/\(repo.slug)/issues/\(number)"
                label = String(candidate)
            } else if let sha = match.sha, sha.contains(where: { "abcdefABCDEF".contains($0) }),
                      let repo = repository(match.commitRepo) {
                path = "/\(repo.slug)/commit/\(sha)"
                label = match.commitRepo.map { "\($0)@\(sha.prefix(7))" } ?? String(sha.prefix(7))
            } else if let mention = match.mention {
                let parts = mention.split(separator: "/")
                path = parts.count == 2 ? "/orgs/\(parts[0])/teams/\(parts[1])" : "/\(mention)"
                label = String(candidate)
            } else {
                continue
            }
            result += AttributedString(PullRequestGitHubEmoji.expand(String(text[start..<candidate.startIndex])))
            var link = AttributedString(label)
            link.link = URL(string: "https://github.com" + path)
            result += link
            start = candidate.endIndex
        }
        result += AttributedString(PullRequestGitHubEmoji.expand(String(text[start...])))
        result.inlinePresentationIntent = intent
        value = result
    }
}

import SwiftUI

struct PullRequestMarkdown: View {
    let text: String
    let baseURL: URL
    var revision: PullRequestMarkdownRevision? = nil
    var reader: GitHubReader? = nil
    var onTaskChange: ((PullRequestMarkdownTask, Bool) -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    @Environment(\.t3Typography) private var typography
    @State private var document = PullRequestMarkdownDocument()
    @Environment(\.openWorkspaceContentLink) private var openWorkspaceContentLink

    var body: some View {
        let blocks = document.blocks(for: .init(text: text, baseURL: baseURL, revision: revision, dark: colorScheme == .dark))
        let openLink = openWorkspaceContentLink
        rows(blocks)
            .environment(\.openURL, OpenURLAction { url in
                openLink(url)
                return .handled
            })
    }

    private var repository: GitHubRepository? {
        GitHubPullRequestReference(url: baseURL.absoluteString)?.repository
    }

    private var palette: T3Palette { T3Palette(colorScheme, themes) }

    private struct Row: Identifiable {
        let id: Int
        let spaceAbove: CGFloat
        var prose: [PullRequestMarkdownProse.Paragraph]
    }

    private func rows(_ blocks: [PullRequestMarkdownBlock]) -> some View {
        var rows: [Row] = []
        for (index, block) in blocks.enumerated() {
            let gap = spacing(before: index, in: blocks)
            if let paragraph = PullRequestMarkdownProse.Paragraph(block, gap: gap) {
                if let last = rows.indices.last, !rows[last].prose.isEmpty {
                    rows[last].prose.append(paragraph)
                } else {
                    rows.append(Row(id: index, spaceAbove: gap, prose: [paragraph]))
                }
            } else {
                rows.append(Row(id: index, spaceAbove: gap, prose: []))
            }
        }
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                if let first = row.prose.first, let last = row.prose.last {
                    PullRequestMarkdownProse(paragraphs: row.prose)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, (row.spaceAbove + first.inset) * typography.scale)
                        .padding(.bottom, last.inset * typography.scale)
                } else {
                    blockRow(blocks[row.id], spaceAbove: row.spaceAbove)
                        .textSelection(.enabled)
                }
            }
        }
        .foregroundStyle(palette.foreground)
    }

    private func blockRow(_ block: PullRequestMarkdownBlock, spaceAbove: CGFloat) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if let task = block.task {
                Toggle(isOn: Binding(get: { task.isChecked }, set: { onTaskChange?(task, $0) })) {
                    block.taskLabel
                }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(onTaskChange == nil)
                .frame(minWidth: 20 * typography.scale, alignment: .leading)
            } else if let marker = block.marker {
                let bullet = marker == "•"
                Text(verbatim: bullet ? ChatMarkdownBlock.bullet(depth: block.listDepth) : marker)
                    .t3Font(size: T3Type.body)
                    .monospacedDigit()
                    .fixedSize()
                    .padding(.trailing, bullet ? 0 : 5 * typography.scale)
                    .frame(minWidth: 20 * typography.scale, alignment: bullet ? .leading : .trailing)
            } else if block.listID != nil {
                Color.clear.frame(width: 20 * typography.scale, height: 0)
            }
            content(block.kind)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, CGFloat(block.quoteDepth) * 13 * typography.scale)
        .padding(.top, spaceAbove * typography.scale)
        .overlay(alignment: .leading) {
            if block.quoteDepth > 0 {
                Rectangle().fill((block.alert?.color ?? palette.mutedForeground).opacity(0.45)).frame(width: 2)
            }
        }
        .padding(.leading, CGFloat(block.listDepth) * 20 * typography.scale)
    }

    private func spacing(before index: Int, in blocks: [PullRequestMarkdownBlock]) -> CGFloat {
        guard index > 0 else { return 0 }
        let block = blocks[index]
        let previous = blocks[index - 1]
        if let list = block.listID, previous.listID == list { return 4 }
        if case .heading = block.kind { return 19 }
        if case .alert = previous.kind { return 4 }
        return 10
    }

    @ViewBuilder
    private func content(_ kind: PullRequestMarkdownBlock.Kind) -> some View {
        switch kind {
        case .paragraph(let text):
            PullRequestMarkdownInline(value: text, expandsImages: true, repository: repository, reader: reader)
                .t3BodyText()
                .fixedSize(horizontal: false, vertical: true)
        case .heading(let level, let text):
            let size = ChatMarkdownBlock.headingSize(level)
            PullRequestMarkdownInline(value: text, repository: repository, reader: reader)
                .t3Font(size: size, weight: .semibold)
                .foregroundStyle(level == 6 ? palette.mutedForeground : palette.foreground)
                .lineSpacing(size * 0.1 * typography.scale)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        case .code(let language, let code):
            PullRequestMarkdownCode(language: language, code: code, palette: palette)
        case .rule:
            Rectangle().fill(palette.border).frame(height: 1)
        case .alert(let alert):
            Label(alert.title, systemImage: alert.icon)
                .t3Font(size: T3Type.body, weight: .semibold)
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
            PullRequestMarkdownTable(columns: columns, rows: rows, palette: palette, repository: repository, reader: reader)
        }
    }
}

private final class PullRequestMarkdownDocument {
    struct Input: Equatable {
        let text: String
        let baseURL: URL
        let revision: PullRequestMarkdownRevision?
        let dark: Bool
    }

    private var input: Input?
    private var blocks: [PullRequestMarkdownBlock] = []

    func blocks(for input: Input) -> [PullRequestMarkdownBlock] {
        if self.input != input {
            self.input = input
            blocks = PullRequestMarkdownBlock.parse(input.text, baseURL: input.baseURL, revision: input.revision, dark: input.dark)
        }
        return blocks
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

    var listID: Int? = nil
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
        let text: AttributedString
    }

    // Join neighboring slices in balanced groups so a long run of links or emphasis does not recopy its prefix.
    static func joined(_ pieces: ArraySlice<AttributedString>) -> AttributedString {
        guard pieces.count > 1 else { return pieces.first ?? AttributedString() }
        let middle = pieces.startIndex + pieces.count / 2
        return joined(pieces[..<middle]) + joined(pieces[middle...])
    }

    static func parse(
        _ source: String, baseURL: URL, revision: PullRequestMarkdownRevision? = nil, dark: Bool = false
    ) -> [Self] {
        guard let document = try? PullRequestMarkdownDisclosures(source: source) else {
            return [.init(kind: .paragraph(AttributedString(source)), marker: nil, listDepth: 0, quoteDepth: 0)]
        }
        let parsed = document.markdown
        let bytes = Array(source.utf8)
        var parts: [Part] = []
        var currentPath: [PresentationIntent.IntentType] = []
        var currentOffset: Int?
        var startsWithPlainText = false
        var fragments: [AttributedString] = []
        func finishPart() {
            guard !fragments.isEmpty else { return }
            parts.append(Part(path: currentPath, offset: currentOffset, startsWithPlainText: startsWithPlainText,
                              text: joined(fragments[...])))
            fragments.removeAll(keepingCapacity: true)
        }
        let runs = Array(parsed.runs)
        var runIndex = 0
        while runIndex < runs.count {
            let run = runs[runIndex]
            let path = run.presentationIntent?.components ?? []
            let raw = String(parsed[run.range].characters)
            let position = run.markdownSourcePosition
            let offset = position.flatMap { document.positions.offset(line: $0.startLine, column: $0.startColumn) }
            let intent = run.inlinePresentationIntent ?? []
            let original: ArraySlice<UInt8>
            if let position, let offset,
               let end = document.positions.offset(line: position.endLine, column: position.endColumn), offset <= end {
                original = bytes[offset...end]
            } else {
                original = []
            }

            let value: AttributedString
            if case .codeBlock = path.first?.kind {
                value = AttributedString(raw)
            } else if intent.contains(.blockHTML) {
                value = htmlBlock(raw[...], baseURL: baseURL, revision: revision, dark: dark)
            } else if intent.contains(.inlineHTML),
                      let html = inlineHTML(in: parsed, runs: runs, index: &runIndex, dark: dark) {
                value = htmlMedia(html.media, link: run.link, baseURL: baseURL, revision: revision)
                    + htmlBlock(html.tail, baseURL: baseURL, revision: revision, dark: dark, hasMedia: true)
            } else if let link = run.link, raw.lowercased().hasPrefix("<img"), original.elementsEqual(raw.utf8),
                      let media = PullRequestMarkdownHTML.singleElement(raw, dark: dark) {
                value = htmlMedia(media, link: link, baseURL: baseURL, revision: revision)
            } else {
                let image = run.imageURL ?? (run.link == nil ? nil : linkedImage(in: original))
                value = inlineRun(raw, intent: intent, link: run.link, image: image, baseURL: baseURL,
                                  revision: revision, original: original)
            }
            if currentPath != path || path.isEmpty {
                finishPart()
            }
            if fragments.isEmpty {
                currentPath = path
                currentOffset = offset
                startsWithPlainText = intent.isEmpty && run.link == nil && run.imageURL == nil
            }
            fragments.append(value)
            runIndex += 1
        }
        finishPart()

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
            let listID = lists.last?.identity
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
                                   listDepth: listDepth, quoteDepth: quoteDepth, listID: listID, alert: alert))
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
                                   listDepth: listDepth, quoteDepth: quoteDepth, listID: listID, alert: alert))
                continue
            default:
                guard !content.characters.isEmpty || marker != nil else {
                    index += 1
                    continue
                }
                for (pieceIndex, piece) in paragraphPieces(content).enumerated() {
                    blocks.append(Self(kind: .paragraph(piece), marker: pieceIndex == 0 ? marker : nil,
                                       listDepth: listDepth, quoteDepth: quoteDepth, listID: listID,
                                       task: pieceIndex == 0 ? task : nil, alert: alert))
                }
                index += 1
                continue
            }
            blocks.append(Self(kind: kind, marker: marker, listDepth: listDepth,
                               quoteDepth: quoteDepth, listID: listID, task: task, alert: alert))
            index += 1
        }
        return blocks
    }

    private static func paragraphPieces(_ content: AttributedString) -> [AttributedString] {
        guard content.runs.contains(where: {
            $0.imageURL != nil || $0[PullRequestMarkdownVideoAttribute.self] != nil
                || $0.link.map(PullRequestMarkdownMedia.isImageLink) == true
        }) else { return [content] }
        var pieces: [AttributedString] = []
        var prose: [AttributedString] = []
        for line in content.characters.split(separator: "\n", omittingEmptySubsequences: false) {
            var value = AttributedString(content[line.startIndex..<line.endIndex])
            let visible = value.runs.filter { !value[$0.range].characters.allSatisfy(\.isWhitespace) }
            if visible.count == 1, let run = visible.first,
               run.imageURL != nil || run[PullRequestMarkdownVideoAttribute.self] != nil {
                value = AttributedString(value[run.range])
            } else if let link = visible.first?.link, PullRequestMarkdownMedia.webURL(link) != nil,
                      visible.allSatisfy({ $0.link == link && $0.imageURL == nil }) {
                let label = String(value.characters).trimmingCharacters(in: .whitespaces)
                if let video = visible.first?[PullRequestMarkdownVideoAttribute.self] {
                    value = AttributedString(label)
                    value.link = link
                    value[PullRequestMarkdownVideoAttribute.self] = PullRequestMarkdownVideo(
                        sources: video.sources, original: video.original, label: label
                    )
                } else if PullRequestMarkdownMedia.isImageLink(link) {
                    value = AttributedString(label)
                    value.link = link
                    value.imageURL = PullRequestMarkdownMedia.fetchURL(for: link)
                }
            }
            if value.runs.count == 1, let run = value.runs.first,
               run.imageURL != nil || run[PullRequestMarkdownVideoAttribute.self] != nil {
                if !prose.isEmpty {
                    pieces.append(joined(prose[...]))
                    prose.removeAll(keepingCapacity: true)
                }
                pieces.append(value)
            } else if !value.characters.isEmpty || !prose.isEmpty {
                if !prose.isEmpty { prose.append(AttributedString("\n")) }
                prose.append(value)
            }
        }
        if !prose.isEmpty { pieces.append(joined(prose[...])) }
        return pieces.isEmpty ? [content] : pieces
    }

    private static func inlineHTML(
        in parsed: AttributedString, runs: [AttributedString.Runs.Run], index: inout Int, dark: Bool
    ) -> (media: PullRequestMarkdownHTML.Element, tail: Substring)? {
        var raw = String(parsed[runs[index].range].characters)
        if let media = PullRequestMarkdownHTML.singleElement(raw, dark: dark) { return (media, "") }
        guard PullRequestMarkdownHTML.startsContainer(raw) else { return nil }
        let path = runs[index].presentationIntent
        let end = min(runs.count, index + 24)
        for next in (index + 1)..<end {
            let run = runs[next]
            let intent = run.inlinePresentationIntent ?? []
            if run.presentationIntent != path, !intent.contains(.blockHTML) { break }
            let text = String(parsed[run.range].characters)
            if !intent.contains(.inlineHTML), !intent.contains(.blockHTML), text.contains("<") { break }
            raw += text
            guard raw.utf8.count <= 16 * 1024 else { break }
            var html = raw[...]
            if let media = PullRequestMarkdownHTML.element(in: &html, dark: dark),
               html.allSatisfy(\.isWhitespace) || intent.contains(.blockHTML) {
                index = next
                return (media, html)
            }
        }
        return nil
    }

    private static func htmlBlock(
        _ raw: Substring, baseURL: URL, revision: PullRequestMarkdownRevision?, dark: Bool, hasMedia: Bool = false
    ) -> AttributedString {
        var html = raw.drop(while: \.isWhitespace)
        var result: [AttributedString] = []
        while let media = PullRequestMarkdownHTML.element(in: &html, dark: dark) {
            if hasMedia || !result.isEmpty { result.append(AttributedString("\n")) }
            result.append(htmlMedia(media, link: nil, baseURL: baseURL, revision: revision))
            html = html.drop(while: \.isWhitespace)
        }
        if (hasMedia || !result.isEmpty), !html.isEmpty, !html.contains("<") {
            result.append(AttributedString("\n"))
            result.append(inlineRun(String(html).trimmingCharacters(in: .whitespacesAndNewlines),
                                    intent: [], link: nil, image: nil, baseURL: baseURL, revision: revision))
        }
        return joined(result[...])
    }

    private static func htmlMedia(
        _ element: PullRequestMarkdownHTML.Element, link: URL?, baseURL: URL, revision: PullRequestMarkdownRevision?
    ) -> AttributedString {
        let link = (element.link.flatMap(URL.init(string:)) ?? link)
            .flatMap { resolve($0, against: baseURL) }.flatMap(PullRequestMarkdownMedia.webURL)
        func safeSources(_ sources: [String]) -> [URL] {
            sources.compactMap {
                guard let url = URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
                return PullRequestMarkdownMedia.resolve(url, baseURL: baseURL, revision: revision)
            }
        }
        switch element.media {
        case .image(let alt, let sources):
            var value = AttributedString(alt.isEmpty ? String(localized: "Image") : alt)
            let source = safeSources(sources).first
            value.imageURL = source.map(PullRequestMarkdownMedia.fetchURL)
            value.link = link ?? source
            return value
        case .video(let label, let sources):
            let sources = safeSources(sources)
            let label = label.flatMap { $0.isEmpty ? nil : $0 } ?? PullRequestMarkdownVideo.defaultLabel
            var value = AttributedString(label)
            value.link = link ?? sources.first
            value[PullRequestMarkdownVideoAttribute.self] = PullRequestMarkdownVideo(
                sources: Array(sources.prefix(4).map(PullRequestMarkdownMedia.fetchURL)), original: value.link, label: label
            )
            return AttributedString("\n") + value + AttributedString("\n")
        }
    }

    private static func summary(_ source: String, baseURL: URL) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        guard let parsed = try? AttributedString(markdown: source, options: options) else { return AttributedString(source) }
        let pieces = parsed.runs.map { run in
            inlineRun(String(parsed[run.range].characters), intent: run.inlinePresentationIntent ?? [],
                      link: nil, image: nil, baseURL: baseURL, revision: nil)
        }
        return joined(pieces[...])
    }

    private static func alertMarker(
        in content: AttributedString, source: [UInt8], offset: Int
    ) -> (PullRequestMarkdownAlert, Int)? {
        guard let marker = String(content.characters).prefixMatch(of: #/\[!([a-zA-Z]+)\](?:[^\S\n]*\n|$)/#),
              let alert = PullRequestMarkdownAlert(rawValue: marker.1.lowercased()),
              source.dropFirst(offset).starts(with: "[!\(marker.1)]".utf8) else { return nil }
        return (alert, marker.0.count)
    }

    static func linkedImage(in source: ArraySlice<UInt8>, wholeLabel: Bool = false) -> URL? {
        guard source.starts(with: "![".utf8) else { return nil }
        let markup = String(decoding: source, as: UTF8.self)
        guard let parsed = try? AttributedString(markdown: markup), !wholeLabel || parsed.runs.count == 1 else { return nil }
        return parsed.runs.first?.imageURL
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
            let imageLink = PullRequestMarkdownMedia.resolve(image, baseURL: baseURL, revision: revision)
            value.imageURL = imageLink.map(PullRequestMarkdownMedia.fetchURL)
            value.link = link.flatMap { resolve($0, against: baseURL) }.flatMap(PullRequestMarkdownMedia.webURL)
                ?? imageLink
        } else if let link {
            value.link = resolve(link, against: baseURL)
            if let url = PullRequestMarkdownMedia.resolve(link, baseURL: baseURL, revision: revision),
               PullRequestMarkdownMedia.isVideoLink(url) {
                value[PullRequestMarkdownVideoAttribute.self] = PullRequestMarkdownVideo(
                    sources: [PullRequestMarkdownMedia.fetchURL(for: url)],
                    original: link.scheme == nil && !link.relativeString.hasPrefix("/") ? url : value.link,
                    label: raw == link.absoluteString ? PullRequestMarkdownVideo.defaultLabel : raw
                )
            }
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

        var pieces: [AttributedString] = []
        var start = text.startIndex
        var escapes = escaped[...]
        for match in text.matches(of: pattern) {
            let candidate = match.candidate
            if !escapes.isEmpty {
                let from = text.utf8.distance(from: text.utf8.startIndex, to: candidate.startIndex)
                let to = text.utf8.distance(from: text.utf8.startIndex, to: candidate.endIndex)
                while let next = escapes.first, next < from { escapes.removeFirst() }
                if let next = escapes.first, next < to { continue }
            }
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
            pieces.append(AttributedString(PullRequestGitHubEmoji.expand(String(text[start..<candidate.startIndex]))))
            var link = AttributedString(label)
            link.link = URL(string: "https://github.com" + path)
            pieces.append(link)
            start = candidate.endIndex
        }
        pieces.append(AttributedString(PullRequestGitHubEmoji.expand(String(text[start...]))))
        value = joined(pieces[...])
        value.inlinePresentationIntent = intent
    }
}

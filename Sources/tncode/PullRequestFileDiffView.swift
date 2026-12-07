import AppKit
import SwiftUI

struct PullRequestFileDiffView: View {
    private typealias Address = PullRequestDiff.LineAddress

    private struct NoteEditor {
        let existing: PullRequestLineComment?
        let selection: PullRequestDiff.Selection?
        var text: String
    }

    private struct Annotations {
        var threads: [Address: [GitHubPullRequestCodeThread]] = [:]
        var notes: [Address: [PullRequestLineComment]] = [:]
    }

    private struct HunkAnchor: Hashable {
        let path: String
        let id: Int
    }

    private struct LineAnchor: Hashable {
        let path: String
        let id: Int
    }

    private struct RevealScroll: Equatable {
        let request: UUID?
        let row: Int?
    }

    private enum ContextIntent {
        case reveal
        case expand(beforeHunk: Int, range: Range<Int>?, edge: PullRequestDiffContext.Edge)
    }

    private struct ContextRequest {
        let intent: ContextIntent
        let id = UUID()
    }

    let file: GitHubPullRequestFile
    let patch: GitHubPullRequestFile.Patch
    let diff: PullRequestDiff?
    let reference: GitHubPullRequestReference
    let head: String
    let commit: String?
    var markdownRevision: PullRequestMarkdownRevision? = nil
    var markdownReader: GitHubReader? = nil
    @ObservedObject var draft: PullRequestReviewDraft
    let canStageNotes: Bool
    let threads: [GitHubPullRequestCodeThread]
    let split: Bool
    let wrap: Bool
    let hideWhitespace: Bool
    let reveal: PullRequestCodeReveal.Target?
    let revealID: UUID?
    let viewportWidth: CGFloat
    let proxy: ScrollViewProxy
    let retry: () -> Void
    let loadContext: (PullRequestDiff) async throws -> PullRequestDiffContext
    let revisionChanged: (Error) -> Void

    @Environment(\.pullRequestPanelActions) private var actions
    @Environment(\.t3Typography) private var typography
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    private var palette: T3Palette { T3Palette(colorScheme, themes) }
    @State private var first: Address?
    @State private var selection: PullRequestDiff.Selection?
    @State private var editor: NoteEditor?
    @State private var context: PullRequestDiffContext?
    @State private var contextRequest: ContextRequest?
    @State private var contextFailure: (Error, ContextIntent)?

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.body")
        VStack(alignment: .leading, spacing: 8) {
            switch patch {
            case .text(_, let partial):
                if partial {
                    status("GitHub supplied part of this diff.", id: "pr-file-diff-partial", canRetry: true)
                }
                if let diff { diffContent(diff) }
            case .unavailable:
                status("GitHub didn’t supply a text diff for this file.", id: "pr-file-diff-unavailable", canRetry: true)
                unplacedAnnotations(threads, notes)
            case .tooLarge:
                status("This diff is too large to display here.", id: "pr-file-diff-too-large", canRetry: true)
                unplacedAnnotations(threads, notes)
            case .binary:
                status("This is a binary file.", id: "pr-file-diff-binary", canRetry: false)
                unplacedAnnotations(threads, notes)
            }
            if let editor { noteEditor(editor) }
            if let selection, editor == nil { selectionActions(selection) }
        }
        .task(id: revealID) {
            guard let diff, mayExpandContext(diff),
                  revealAddresses.contains(where: { address in
                      !diff.hunks.contains { $0.lines.contains { $0.address(on: address.side) == address } }
                  }) else { return }
            requestContext(.reveal)
        }
        .task(id: contextRequest?.id) {
            if let request = contextRequest, let diff { await fetchContext(request, diff: diff) }
        }
    }

    private var notes: [PullRequestLineComment] {
        guard commit == nil else { return [] }
        return draft.comments.filter { $0.path == file.path }
    }

    private func status(_ title: LocalizedStringKey, id: String, canRetry: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.status")
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).foregroundStyle(.secondary).accessibilityIdentifier(id)
            if canRetry { Button("Try loading full diff", action: retry).accessibilityIdentifier("pr-file-load-patch") }
        }
        .t3Font(.caption)
    }

    private func diffContent(_ diff: PullRequestDiff) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.diffContent")
        let gaps = context?.gaps ?? diff.contextGaps() ?? [:]
        let sections = (0...diff.hunks.count).map { context?.sections(before: $0) ?? [] }
        let expandedLines = sections.flatMap { $0 }.flatMap { section -> [PullRequestDiff.Line] in
            if case .lines(_, let lines) = section { return lines }
            return []
        }
        let lines = diff.hunks.flatMap(\.lines) + expandedLines
        let addresses = Set(lines.flatMap(\.addresses))
        var annotations = Annotations()
        var orphanThreads: [GitHubPullRequestCodeThread] = []
        var orphanNotes: [PullRequestLineComment] = []
        for thread in threads {
            if let address = thread.anchor, addresses.contains(address) { annotations.threads[address, default: []].append(thread) }
            else { orphanThreads.append(thread) }
        }
        for note in notes {
            let address = Address(side: note.side, number: note.line)
            if note.headOID == head, addresses.contains(address) { annotations.notes[address, default: []].append(note) }
            else { orphanNotes.append(note) }
        }
        var preserved = Set(annotations.threads.keys).union(annotations.notes.keys).union(revealAddresses)
        if let selection { preserved.formUnion(selection.lines.flatMap(\.addresses)) }

        let hunks = diff.hunks.map {
            ($0, $0.rows(split: split, ignoringWhitespace: hideWhitespace, preserving: preserved))
        }
        let revealRow = revealAddresses.lazy.compactMap { address in
            hunks.lazy.compactMap { $0.1.first { $0.addresses.contains(address) } }.first?.id
                ?? expandedLines.first { $0.address(on: address.side) == address }?.id
        }.first
        let targetMissing = revealAddresses.contains { !addresses.contains($0) }
        let showExpanders = mayExpandContext(diff) && contextFailure == nil
        let font = typography.codeNSFont
        let lineWidth = wrap ? 0 : lines.lazy.map {
            ceil((($0.text.replacingOccurrences(of: "\t", with: "    ")) as NSString).size(withAttributes: [.font: font]).width)
        }.max() ?? 0
        let highestLine = diff.hunks.last.map { max($0.new.upperBound, $0.old.upperBound) } ?? 1
        let gutterWidth = max(24, ceil(("0" as NSString).size(withAttributes: [.font: font]).width * CGFloat(String(highestLine).count)) + 4)
        let contentWidth = max(viewportWidth, split ? 2 * (gutterWidth + lineWidth + 16) : 2 * gutterWidth + lineWidth + 16)

        return VStack(alignment: .leading, spacing: 6) {
            if let (error, intent) = contextFailure {
                HStack(alignment: .firstTextBaseline) {
                    Text(error.localizedDescription).foregroundStyle(.secondary)
                    if !(error is PullRequestDiffContextError) {
                        Button("Retry context") { requestContext(intent) }
                    }
                }
                .t3Font(.caption)
                .accessibilityIdentifier("pr-diff-context-error")
            } else if contextRequest != nil {
                ProgressView("Loading unchanged lines…").controlSize(.small).t3Font(.caption)
            } else if case .text(_, false) = patch, !diff.hasCompleteHunks || diff.contextGaps() == nil {
                status("Unchanged lines require a complete diff.", id: "pr-diff-context-incomplete", canRetry: true)
            }
            if targetMissing, contextRequest == nil {
                Text("The linked line is outside the displayed diff.")
                    .t3Font(.caption).foregroundStyle(.secondary)
            }
            if hunks.count(where: { !$0.1.isEmpty }) > 1 {
                Menu("Jump to hunk") {
                    ForEach(hunks.filter { !$0.1.isEmpty }, id: \.0.id) { hunk, _ in
                        Button {
                            proxy.scrollTo(HunkAnchor(path: file.path, id: hunk.id), anchor: .top)
                        } label: {
                            Text(verbatim: hunk.header)
                        }
                    }
                }
                .fixedSize()
                .t3Font(.caption)
            }
            let content = LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(0...hunks.count, id: \.self) { index in
                    if context == nil, showExpanders,
                       gaps[index] != nil || index == hunks.count {
                        contextControl(before: index, hunkCount: hunks.count, gap: gaps[index],
                                       range: gaps[index]?.new, width: viewportWidth)
                    }
                    ForEach(sections[index]) { section in
                        switch section {
                        case .hidden(let range):
                            contextControl(before: index, hunkCount: hunks.count, gap: gaps[index],
                                           range: range, width: viewportWidth)
                        case .lines(_, let lines):
                            ForEach(lines) { line in
                                annotatedRow(.init(old: line, new: line), diff: diff, annotations: annotations,
                                             contentWidth: contentWidth, viewportWidth: viewportWidth, gutterWidth: gutterWidth)
                            }
                        }
                    }
                    if index < hunks.count, !hunks[index].1.isEmpty {
                        let (hunk, rows) = hunks[index]
                        if hunks.count > 1 { hunkHeader(hunk).id(HunkAnchor(path: file.path, id: hunk.id)) }
                        ForEach(rows) { row in
                            annotatedRow(row, diff: diff, annotations: annotations,
                                         contentWidth: contentWidth, viewportWidth: viewportWidth, gutterWidth: gutterWidth)
                        }
                    }
                }
                if hunks.allSatisfy({ $0.1.isEmpty }) && expandedLines.isEmpty {
                    Text("No diff lines to display.").t3Font(.caption).foregroundStyle(.secondary).padding(8)
                }
                unplacedAnnotations(orphanThreads, orphanNotes)
                    .frame(width: viewportWidth, alignment: .leading)
            }
            .frame(width: contentWidth, alignment: .leading)
            Group {
                if wrap { content }
                else { ScrollView(.horizontal) { content } }
            }
            .accessibilityIdentifier("pr-file-diff-text")
            .task(id: RevealScroll(request: revealID, row: revealRow)) {
                if let revealRow {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(LineAnchor(path: file.path, id: revealRow), anchor: .center)
                }
            }
        }
    }

    private func annotatedRow(_ row: PullRequestDiff.Row, diff: PullRequestDiff, annotations: Annotations,
                              contentWidth: CGFloat, viewportWidth: CGFloat, gutterWidth: CGFloat) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.annotatedRow")
        return VStack(alignment: .leading, spacing: 0) {
            codeRow(row, columnWidth: (contentWidth - 1) / 2, gutterWidth: gutterWidth, diff: diff)
            ForEach(row.addresses, id: \.self) { address in
                ForEach(annotations.threads[address, default: []]) { thread in
                    threadAnnotation(thread).frame(width: viewportWidth, alignment: .leading)
                }
                ForEach(annotations.notes[address, default: []]) { note in
                    noteAnnotation(note).frame(width: viewportWidth, alignment: .leading)
                }
            }
        }
        .id(LineAnchor(path: file.path, id: row.id))
    }

    private var revealAddresses: [Address] { [reveal?.start, reveal?.end].compactMap { $0 } }

    private func mayExpandContext(_ diff: PullRequestDiff) -> Bool {
        guard case .text(_, false) = patch, file.status != "added", file.status != "removed" else { return false }
        return diff.contextGaps() != nil
    }

    private func contextControl(before index: Int, hunkCount: Int, gap: PullRequestDiffContext.Gap?,
                                range: Range<Int>?, width: CGFloat) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.contextControl")
        return HStack(spacing: 8) {
            if index > 0 || range?.lowerBound != gap?.new.lowerBound {
                Button {
                    requestContext(.expand(beforeHunk: index, range: range, edge: .start))
                } label: {
                    Image(systemName: "arrow.down.to.line").accessibilityLabel("Expand context down")
                }
                .help("Expand context down")
            }
            if index < hunkCount || range?.upperBound != gap?.new.upperBound {
                Button {
                    requestContext(.expand(beforeHunk: index, range: range, edge: .end))
                } label: {
                    Image(systemName: "arrow.up.to.line").accessibilityLabel("Expand context up")
                }
                .help("Expand context up")
            }
            if let range {
                Text("\(range.count) hidden lines")
            } else {
                Text("Show unchanged lines")
            }
        }
        .t3Font(.caption)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .frame(width: width, alignment: .leading)
        .background(Color.secondary.opacity(0.09))
        .disabled(contextRequest != nil)
        .accessibilityIdentifier("pr-diff-context-\(index)")
    }

    private func requestContext(_ intent: ContextIntent) {
        guard contextRequest == nil else { return }
        if var context {
            apply(intent, to: &context)
            self.context = context
        } else {
            contextFailure = nil
            contextRequest = ContextRequest(intent: intent)
        }
    }

    @MainActor
    private func fetchContext(_ request: ContextRequest, diff: PullRequestDiff) async {
        do {
            var loaded = try await loadContext(diff)
            guard !Task.isCancelled, contextRequest?.id == request.id else { return }
            apply(request.intent, to: &loaded)
            context = loaded
        } catch {
            guard !Task.isCancelled, contextRequest?.id == request.id else { return }
            if error is GitHubPullRequestFilesError { revisionChanged(error) }
            else { contextFailure = (error, request.intent) }
        }
        contextRequest = nil
    }

    private func apply(_ intent: ContextIntent, to context: inout PullRequestDiffContext) {
        switch intent {
        case .reveal:
            context.reveal(revealAddresses)
        case let .expand(index, range, edge):
            if let range = range ?? context.gaps[index]?.new { context.expand(range, from: edge) }
        }
    }

    private func hunkHeader(_ hunk: PullRequestDiff.Hunk) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.hunkHeader")
        return Text(verbatim: hunk.header)
            .t3CodeFont()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.08))
    }

    @ViewBuilder
    private func codeRow(_ row: PullRequestDiff.Row, columnWidth: CGFloat, gutterWidth: CGFloat,
                         diff: PullRequestDiff) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.codeRow")
        if split {
            HStack(alignment: .top, spacing: 0) {
                splitCell(row.old, side: .left, width: columnWidth, gutterWidth: gutterWidth, diff: diff)
                Divider()
                splitCell(row.new, side: .right, width: columnWidth, gutterWidth: gutterWidth, diff: diff)
            }
        } else if let line = row.new ?? row.old {
            HStack(alignment: .top, spacing: 0) {
                Rectangle().fill(changeColor(line)).frame(width: 3)
                if line.kind == .context {
                    gutter(line.address(on: .left), width: gutterWidth, diff: diff)
                }
                gutter(line.address(on: line.kind == .removal ? .left : .right), width: gutterWidth, diff: diff)
                lineText(line)
            }
            .background(lineColor(line))
        }
    }

    private func splitCell(_ line: PullRequestDiff.Line?, side: PullRequestLineComment.Side,
                           width: CGFloat, gutterWidth: CGFloat, diff: PullRequestDiff) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.splitCell")
        return HStack(alignment: .top, spacing: 0) {
            gutter(line?.address(on: side), width: gutterWidth, diff: diff)
            if let line {
                lineText(line)
            } else {
                Spacer(minLength: 0)
            }
        }
        .frame(width: max(0, width), alignment: .leading)
        .background(line.map(lineColor) ?? Color.secondary.opacity(0.06))
    }

    private func lineText(_ line: PullRequestDiff.Line) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.lineText")
        return PullRequestSyntaxText(code: line.text.isEmpty ? " " : line.text.replacingOccurrences(of: "\t", with: "    "),
                              language: (file.path as NSString).pathExtension, palette: palette)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .accessibilityLabel(Text(verbatim: line.marker + " " + line.text))
            .accessibilityIdentifier("pr-file-diff-line-\(line.id)")
    }

    @ViewBuilder
    private func gutter(_ address: Address?, width: CGFloat, diff: PullRequestDiff) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.gutter")
        if let address {
            Button {
                select(address, extending: NSEvent.modifierFlags.contains(.shift), in: diff)
            } label: {
                Text(verbatim: String(address.number))
                    .t3CodeFont()
                    .foregroundStyle(.secondary)
                    .frame(width: width, alignment: .trailing)
                    .padding(.trailing, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(isHighlighted(address) ? Color.accentColor.opacity(0.22) : Color.clear)
            .help("Shift-click line numbers to select a range.")
            .accessibilityLabel(address.side == .left ? Text("Old line \(address.number)") : Text("New line \(address.number)"))
            .accessibilityAddTraits(selection?.contains(address) == true ? .isSelected : [])
            .contextMenu {
                Button("Select line") { select(address, extending: false, in: diff) }
                if first?.side == address.side, first != address {
                    Button("Extend selection to this line") { select(address, extending: true, in: diff) }
                }
            }
        } else {
            Color.clear.frame(width: width + 4, height: 1).accessibilityHidden(true)
        }
    }

    private func isHighlighted(_ address: Address) -> Bool {
        if selection?.contains(address) == true { return true }
        guard let start = reveal?.start else { return false }
        guard let end = reveal?.end, start.side == end.side else {
            return address == start || address == reveal?.end
        }
        return address.side == start.side && (min(start.number, end.number)...max(start.number, end.number)).contains(address.number)
    }

    private func changeColor(_ line: PullRequestDiff.Line) -> Color {
        switch line.kind {
        case .context: .clear
        case .addition: palette.success
        case .removal: palette.destructiveForeground
        }
    }

    private func lineColor(_ line: PullRequestDiff.Line) -> Color {
        switch line.kind {
        case .context: .clear
        case .addition: palette.isDefaultTheme ? Color(hex: palette.isDark ? 0x02110B : 0xECF9F4) : palette.success.opacity(0.1)
        case .removal: palette.isDefaultTheme ? Color(hex: palette.isDark ? 0x170705 : 0xFEF0F0) : palette.destructiveForeground.opacity(0.1)
        }
    }

    private func select(_ address: Address, extending: Bool, in diff: PullRequestDiff) {
        if extending, let first,
           let range = diff.selection(from: first, to: address) ?? context?.selection(from: first, to: address) {
            selection = range
        } else {
            first = address
            selection = diff.selection(from: address, to: address)
                ?? context?.selection(from: address, to: address)
        }
    }

    private func selectionActions(_ selection: PullRequestDiff.Selection) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.selectionActions")
        return HStack {
            if canStageNotes, commit == nil,
               let original = diff?.selection(from: selection.start, to: selection.end) {
                Button("Add review note") {
                    editor = NoteEditor(existing: nil, selection: original, text: "")
                }
            } else if canStageNotes, commit != nil {
                Text("Switch to All commits to add review notes.").foregroundStyle(.secondary)
            }
            if let add = actions.addToChat {
                Button("Add to chat") { add(snippet(selection)) }
            }
            if let ask = actions.startThread {
                Button("Ask about selection") {
                    let question = String(localized: "Explain this pull request change.")
                    ask(question + "\n\n" + snippet(selection))
                }
            }
            Spacer(minLength: 0)
            Button {
                first = nil
                self.selection = nil
            } label: {
                Image(systemName: "xmark").accessibilityLabel("Clear line selection")
            }
            .buttonStyle(.plain)
        }
        .t3Font(.caption)
    }

    private func snippet(_ selection: PullRequestDiff.Selection) -> String {
        let root = reference.url
        let url = commit.map { root.appendingPathComponent("commits").appendingPathComponent($0) }
            ?? root.appendingPathComponent("files")
        let anchor = PullRequestCodeReveal.anchor(path: file.path, start: selection.start, end: selection.end)
        let lines = selection.lines.prefix(80).map { "    " + $0.marker + String($0.text.prefix(500)) }
        return url.absoluteString + "#" + anchor + "\n\n" + lines.joined(separator: "\n")
    }

    private func noteEditor(_ editor: NoteEditor) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.noteEditor")
        return VStack(alignment: .leading, spacing: 6) {
            Text(editor.existing == nil ? "Add review note" : "Edit review note").t3Font(.caption, weight: .semibold)
            TextEditor(text: Binding(get: { self.editor?.text ?? "" }, set: { self.editor?.text = $0 }))
                .t3Font(.body)
                .frame(minHeight: 60, maxHeight: 110)
                .border(Color.secondary.opacity(0.25))
                .accessibilityLabel("Review note")
            HStack {
                Button("Cancel") { self.editor = nil }
                Button(editor.existing == nil ? "Stage review note" : "Save review note") { save(editor) }
                    .disabled(editor.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Spacer(minLength: 0)
            }
        }
        .t3Font(.caption)
    }

    private func save(_ editor: NoteEditor) {
        let text = editor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let existing = editor.existing,
           let index = draft.comments.firstIndex(where: { $0.id == existing.id }) {
            draft.comments[index].body = text
        } else if let selection = editor.selection {
            draft.comments.append(selection.reviewComment(path: file.path, head: head, body: text))
        }
        self.editor = nil
        first = nil
        selection = nil
    }

    private func noteAnnotation(_ note: PullRequestLineComment) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.noteAnnotation")
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(note.headOID == head ? "Staged review note" : "Staged review note on an earlier revision")
                    .t3Font(.caption, weight: .semibold)
                Spacer(minLength: 0)
                Button("Edit review note") { editor = NoteEditor(existing: note, selection: nil, text: note.body) }
                Button("Delete review note") {
                    if editor?.existing?.id == note.id { editor = nil }
                    draft.comments.removeAll { $0.id == note.id }
                }
                if let openReview = actions.openReview {
                    Button("Open review", action: openReview)
                }
            }
            PullRequestMarkdown(text: note.body, baseURL: reference.url, revision: markdownRevision, reader: markdownReader)
        }
        .t3Font(.caption)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.09))
    }

    private func threadAnnotation(_ thread: GitHubPullRequestCodeThread) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.threadAnnotation")
        return DisclosureGroup {
            ForEach(thread.comments.nodes.compactMap { $0 }) { comment in
                VStack(alignment: .leading, spacing: 4) {
                    if let author = comment.author { Text(verbatim: "@\(author.login)").t3Font(.caption, weight: .semibold) }
                    PullRequestMarkdown(text: comment.body, baseURL: reference.url,
                                        revision: markdownRevision, reader: markdownReader)
                    if let url = comment.discussionURL(in: reference) {
                        if let openDiscussion = actions.openDiscussion {
                            Button("Open discussion in Timeline") { openDiscussion(url) }
                        } else {
                            Link("Open discussion on GitHub", destination: url)
                        }
                    }
                }
                .padding(.vertical, 3)
            }
            if thread.comments.pageInfo.hasNextPage,
               let url = thread.comments.nodes.compactMap({ $0?.url }).first,
               GitHubPullRequestReference.webLink(url.absoluteString)?.reference == reference {
                Link("Read full thread on GitHub", destination: url)
            }
        } label: {
            if thread.isOutdated {
                Text("Outdated review thread")
            } else if thread.isResolved {
                Text("Resolved review thread")
            } else {
                Text("Review thread")
            }
        }
        .t3Font(.caption)
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.09))
    }

    @ViewBuilder
    private func unplacedAnnotations(_ threads: [GitHubPullRequestCodeThread], _ notes: [PullRequestLineComment]) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFileDiffView.unplacedAnnotations")
        if !threads.isEmpty || !notes.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Review notes outside the displayed lines").t3Font(.caption, weight: .semibold)
                ForEach(threads) { threadAnnotation($0) }
                ForEach(notes) { noteAnnotation($0) }
            }
            .padding(.vertical, 5)
        }
    }
}

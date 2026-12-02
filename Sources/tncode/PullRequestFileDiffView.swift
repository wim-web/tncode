import AppKit
import SwiftUI

struct PullRequestFileDiffView: View {
    private typealias Address = PullRequestDiff.LineAddress

    private struct NoteEditor {
        let existing: PullRequestLineComment?
        let selection: PullRequestDiff.Selection?
        var text: String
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
    let retry: () -> Void

    @Environment(\.pullRequestPanelActions) private var actions
    @Environment(\.t3Typography) private var typography
    @State private var first: Address?
    @State private var selection: PullRequestDiff.Selection?
    @State private var editor: NoteEditor?

    var body: some View {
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
    }

    private var notes: [PullRequestLineComment] {
        guard commit == nil else { return [] }
        return draft.comments.filter { $0.path == file.path }
    }

    private func status(_ title: LocalizedStringKey, id: String, canRetry: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).foregroundStyle(.secondary).accessibilityIdentifier(id)
            if canRetry { Button("Try loading full diff", action: retry).accessibilityIdentifier("pr-file-load-patch") }
        }
        .t3Font(.caption)
    }

    private func diffContent(_ diff: PullRequestDiff) -> some View {
        let addresses = Set(diff.hunks.flatMap(\.lines).flatMap(\.addresses))
        let inlineThreads = Dictionary(grouping: threads.compactMap { thread in
            thread.anchor.flatMap { addresses.contains($0) ? ($0, thread) : nil }
        }, by: \.0)
        let inlineNotes = Dictionary(grouping: notes.compactMap { note -> (Address, PullRequestLineComment)? in
            let address = Address(side: note.side, number: note.line)
            return note.headOID == head && addresses.contains(address) ? (address, note) : nil
        }, by: \.0)
        var preserved = Set(inlineThreads.keys).union(inlineNotes.keys)
        if let start = reveal?.start { preserved.insert(start) }
        if let end = reveal?.end { preserved.insert(end) }
        if let selection { preserved.formUnion(selection.lines.flatMap(\.addresses)) }

        let hunks = diff.hunks.map {
            ($0, $0.rows(split: split, ignoringWhitespace: hideWhitespace, preserving: preserved))
        }
        let revealRow = reveal?.start.flatMap { address in
            hunks.lazy.compactMap { $0.1.first { $0.addresses.contains(address) } }.first?.id
        }
        let targetMissing = reveal?.start != nil && revealRow == nil
        let orphanThreads = threads.filter { !($0.anchor.map(addresses.contains) ?? false) }
        let orphanNotes = notes.filter { $0.headOID != head || !addresses.contains(Address(side: $0.side, number: $0.line)) }
        let font = typography.codeNSFont
        let lineWidth = wrap ? 0 : diff.hunks.lazy.flatMap(\.lines).map {
            ceil((($0.text.replacingOccurrences(of: "\t", with: "    ")) as NSString).size(withAttributes: [.font: font]).width)
        }.max() ?? 0
        let gutterWidth = max(36, ceil(font.maximumAdvancement.width * 4))

        return VStack(alignment: .leading, spacing: 6) {
            if targetMissing {
                Text("The linked line is outside the displayed diff.")
                    .t3Font(.caption).foregroundStyle(.secondary)
            }
            GeometryReader { viewport in
                let contentWidth = max(viewport.size.width, split ? 2 * (gutterWidth + lineWidth + 36) : 2 * gutterWidth + lineWidth + 36)
                ScrollViewReader { proxy in
                    ScrollView(wrap ? .vertical : [.horizontal, .vertical]) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(hunks, id: \.0.id) { hunk, rows in
                                if !rows.isEmpty {
                                    hunkHeader(hunk)
                                    ForEach(rows) { row in
                                        VStack(alignment: .leading, spacing: 0) {
                                            codeRow(row, columnWidth: (contentWidth - 1) / 2, gutterWidth: gutterWidth, diff: diff)
                                            ForEach(row.addresses, id: \.self) { address in
                                                ForEach(inlineThreads[address, default: []].map(\.1)) { thread in
                                                    threadAnnotation(thread)
                                                }
                                                ForEach(inlineNotes[address, default: []].map(\.1)) { note in
                                                    noteAnnotation(note)
                                                }
                                            }
                                        }
                                        .id(row.id)
                                    }
                                }
                            }
                            if hunks.allSatisfy({ $0.1.isEmpty }) {
                                Text("No diff lines to display.").t3Font(.caption).foregroundStyle(.secondary).padding(8)
                            }
                            unplacedAnnotations(orphanThreads, orphanNotes)
                        }
                        .frame(width: contentWidth, alignment: .leading)
                    }
                    .accessibilityIdentifier("pr-file-diff-text")
                    .task(id: revealRow) {
                        if let revealRow { proxy.scrollTo(revealRow, anchor: .center) }
                    }
                }
            }
        }
    }

    private func hunkHeader(_ hunk: PullRequestDiff.Hunk) -> some View {
        Text(verbatim: hunk.header)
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
        if split {
            HStack(alignment: .top, spacing: 0) {
                splitCell(row.old, side: .left, width: columnWidth, gutterWidth: gutterWidth, diff: diff)
                Divider()
                splitCell(row.new, side: .right, width: columnWidth, gutterWidth: gutterWidth, diff: diff)
            }
        } else if let line = row.new ?? row.old {
            HStack(alignment: .top, spacing: 0) {
                gutter(line.address(on: .left), width: gutterWidth, diff: diff)
                gutter(line.address(on: .right), width: gutterWidth, diff: diff)
                lineText(line)
            }
            .background(lineColor(line))
        }
    }

    private func splitCell(_ line: PullRequestDiff.Line?, side: PullRequestLineComment.Side,
                           width: CGFloat, gutterWidth: CGFloat, diff: PullRequestDiff) -> some View {
        HStack(alignment: .top, spacing: 0) {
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
        Text(verbatim: line.marker + " " + line.text.replacingOccurrences(of: "\t", with: "    "))
            .t3CodeFont()
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("pr-file-diff-line-\(line.id)")
    }

    @ViewBuilder
    private func gutter(_ address: Address?, width: CGFloat, diff: PullRequestDiff) -> some View {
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

    private func lineColor(_ line: PullRequestDiff.Line) -> Color {
        switch line.kind {
        case .context: .clear
        case .addition: .green.opacity(0.13)
        case .removal: .red.opacity(0.13)
        }
    }

    private func select(_ address: Address, extending: Bool, in diff: PullRequestDiff) {
        if extending, let first, let range = diff.selection(from: first, to: address) {
            selection = range
        } else {
            first = address
            selection = diff.selection(from: address, to: address)
        }
    }

    private func selectionActions(_ selection: PullRequestDiff.Selection) -> some View {
        HStack {
            if canStageNotes && commit == nil {
                Button("Add review note") {
                    editor = NoteEditor(existing: nil, selection: selection, text: "")
                }
            } else if canStageNotes {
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
        VStack(alignment: .leading, spacing: 6) {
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
        VStack(alignment: .leading, spacing: 4) {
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
        DisclosureGroup {
            ForEach(thread.comments.nodes.compactMap { $0 }) { comment in
                VStack(alignment: .leading, spacing: 4) {
                    if let author = comment.author { Text(verbatim: "@\(author.login)").t3Font(.caption, weight: .semibold) }
                    PullRequestMarkdown(text: comment.body, baseURL: reference.url,
                                        revision: markdownRevision, reader: markdownReader)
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

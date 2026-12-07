import SwiftUI

struct PullRequestGuideView: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    @ObservedObject var model: WorkspaceModel
    let refresh: () -> Void
    @Environment(\.pullRequestPanelActions) private var actions

    private var state: PullRequestGuideState? { model.pullRequestGuides[details.reference] }
    private var isRunning: Bool { state?.run.isRunning == true }
    private var failure: Error? {
        if case let .failed(error, headOID) = state?.run, headOID == nil || headOID == details.headOID { return error }
        return nil
    }
    private var isStale: Bool {
        if case .revisionChanged? = failure as? GitHubPullRequestFilesError { return true }
        return state?.guide.map { $0.headOID != details.headOID } ?? false
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.body")
        Group {
            if let guide = state?.guide {
                tour(guide)
            } else {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: details.reference) { model.loadPullRequestGuide(for: details.reference) }
        .accessibilityIdentifier("pr-guide")
    }

    private var emptyState: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.emptyState")
        return ScrollView {
            VStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .t3GlyphFont(size: 24)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                if isRunning {
                    ProgressView("Writing a review guide…").controlSize(.small)
                    Text("You can leave this tab while the model reads the change.")
                        .foregroundStyle(.secondary)
                } else {
                    Text(failure == nil ? "No review guide yet" : "Could not write a review guide")
                        .t3Font(.headline)
                    if let failure {
                        Text(verbatim: failure.localizedDescription).foregroundStyle(.secondary)
                    } else {
                        Text("Walk through the change in reading order and see where your judgment is needed.")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        if isStale { Button("Refresh pull request", action: refresh) }
                        writeButton(failure == nil ? "Write guide" : "Try again")
                    }
                }
            }
            .t3Font(.subheadline)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 360)
            .frame(maxWidth: .infinity)
            .padding(24)
            .reportPullRequestScrollOffset()
        }
        .defaultScrollAnchor(.center)
    }

    private func tour(_ guide: PullRequestGuide) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.tour")
        let stop = guide.stops[guide.position]
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    stopsMenu(guide)
                    Spacer(minLength: 4)
                    if isRunning {
                        ProgressView("Rewriting guide…").controlSize(.small)
                    } else {
                        writeButton("Rewrite")
                    }
                }
                .t3Font(.caption)
                if isStale {
                    HStack(alignment: .firstTextBaseline) {
                        Label("This guide was written for an earlier revision.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        Spacer(minLength: 4)
                        Button("Refresh pull request", action: refresh)
                    }
                    .t3Font(.caption)
                }
                if let failure {
                    Text(verbatim: failure.localizedDescription).t3Font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(12)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(verbatim: stop.title).t3Font(.title3, weight: .semibold)
                    if !stop.summary.isEmpty { prose(stop.summary) }
                    if let attention = stop.attention { decision(attention) }
                    if guide.limitedContext {
                        Text("This guide covers part of the pull request.")
                            .t3Font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(stop.excerpts.indices, id: \.self) { index in
                        excerpt(stop.excerpts[index])
                    }
                    if !stop.notes.isEmpty { notes(stop.notes) }
                    if !stop.files.isEmpty { files(stop.files) }
                    questions(stop.questions, guide: guide)
                    navigation(guide)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .id(guide.generatedAt)
            .id(guide.position)
            .reportPullRequestScrollOffset()
        }
    }

    private func stopsMenu(_ guide: PullRequestGuide) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.stopsMenu")
        return Menu {
            ForEach(guide.stops.indices, id: \.self) { index in
                Button {
                    model.setPullRequestGuidePosition(index, for: guide)
                } label: {
                    Label(guide.stops[index].title, systemImage: guide.seen.contains(index) ? "checkmark.circle"
                          : guide.position == index ? "circle.fill" : "circle")
                }
            }
        } label: {
            Label("Stop \(guide.position + 1) of \(guide.stops.count)", systemImage: "list.bullet")
                .monospacedDigit()
        }
        .fixedSize()
        .accessibilityIdentifier("pr-guide-stops")
    }

    private func prose(_ text: String) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.prose")
        return PullRequestMarkdown(text: text, baseURL: details.url)
    }

    private func decision(_ attention: PullRequestGuide.Attention) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.decision")
        return VStack(alignment: .leading, spacing: 6) {
            Label(attention.kind.label, systemImage: "eye")
                .t3Font(.caption, weight: .semibold)
            prose(attention.note)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    }

    private func excerpt(_ excerpt: PullRequestGuide.Excerpt) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.excerpt")
        let anchor = excerpt.anchor
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: anchor.path)
                    .t3CodeFont()
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(anchor.path)
                Spacer(minLength: 4)
                if !isStale, actions.openDiffLine != nil || actions.openFile != nil {
                    Button("Open in Code") {
                        if let open = actions.openDiffLine {
                            open(anchor.path, anchor.start, anchor.side == .new ? .right : .left)
                        } else {
                            actions.openFile?(anchor.path, anchor.side == .new ? anchor.start : nil)
                        }
                    }
                    .t3Font(.caption)
                    .fixedSize()
                }
            }
            if !anchor.caption.isEmpty { prose(anchor.caption) }
            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(excerpt.lines.indices, id: \.self) { index in
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(verbatim: String(anchor.start + index))
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 36, alignment: .trailing)
                            Text(verbatim: excerpt.lines[index]).textSelection(.enabled)
                        }
                    }
                }
                .t3CodeFont()
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(10)
        .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    }

    private func notes(_ notes: [PullRequestGuide.Note]) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.notes")
        return VStack(alignment: .leading, spacing: 8) {
            Text("Reading notes").t3Font(.caption, weight: .semibold)
            ForEach(notes.indices, id: \.self) { index in
                let note = notes[index]
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: note.title).t3Font(.callout, weight: .medium)
                    Text(verbatim: note.path + ":" + String(note.line)).t3CodeFont().foregroundStyle(.secondary)
                    if !note.body.isEmpty { prose(note.body) }
                }
            }
        }
    }

    private func files(_ files: [PullRequestGuide.File]) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.files")
        return VStack(alignment: .leading, spacing: 8) {
            Text("Files in this stop").t3Font(.caption, weight: .semibold)
            ForEach(files.indices, id: \.self) { index in
                let file = files[index]
                VStack(alignment: .leading, spacing: 4) {
                    if !isStale, let openFile = actions.openFile {
                        Button { openFile(file.path, nil) } label: {
                            Label(file.path, systemImage: "doc")
                                .t3CodeFont()
                        }
                        .buttonStyle(.link)
                    } else {
                        Text(verbatim: file.path).t3CodeFont()
                    }
                    if !file.note.isEmpty { prose(file.note) }
                }
            }
        }
    }

    @ViewBuilder
    private func questions(_ questions: [String], guide: PullRequestGuide) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.questions")
        if !questions.isEmpty || actions.addToChat != nil {
            VStack(alignment: .leading, spacing: 8) {
                Text("Questions to consider").t3Font(.caption, weight: .semibold)
                ForEach(questions.indices, id: \.self) { index in
                    let question = questions[index]
                    if let addToChat = actions.addToChat {
                        Button {
                            addToChat(guide.question(question, at: guide.position))
                        } label: {
                            Label(question, systemImage: "bubble.left")
                                .multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.link)
                    } else {
                        Text(verbatim: question)
                    }
                }
                if let addToChat = actions.addToChat {
                    Button("Ask about this stop") {
                        addToChat(guide.question(String(localized: "Can you explain the rationale for this change?"),
                                                  at: guide.position))
                    }
                }
            }
            .t3Font(.callout)
        }
    }

    private func navigation(_ guide: PullRequestGuide) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.navigation")
        return HStack {
            Button("Previous stop") { model.setPullRequestGuidePosition(guide.position - 1, for: guide) }
                .disabled(guide.position == 0)
            Spacer(minLength: 4)
            if guide.position + 1 < guide.stops.count {
                Button("Next stop") { model.setPullRequestGuidePosition(guide.position + 1, for: guide) }
            } else if !isStale, let openReview = actions.openReview {
                Button("Finish review") {
                    model.setPullRequestGuidePosition(guide.position, for: guide, finishing: true)
                    openReview()
                }
            }
        }
        .t3Font(.caption)
    }

    private func writeButton(_ label: LocalizedStringKey) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideView.writeButton")
        return Button(label) { Task { await model.writePullRequestGuide(reader: reader, details: details) } }
            .accessibilityIdentifier("pr-guide-write")
    }
}

private extension PullRequestGuide.Attention.Kind {
    var label: LocalizedStringKey {
        switch self {
        case .tradeoff: "A tradeoff to weigh"
        case .contract: "A contract to check"
        case .product: "A product call"
        case .risk: "A risk to judge"
        case .accessibility: "An accessibility call"
        }
    }
}

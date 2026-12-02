import SwiftUI

struct PullRequestOverviewTitle: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let refresh: () -> Void

    var body: some View {
        PullRequestTitleEditor(reader: reader, details: details, refresh: refresh)
            .id(details.reference)
    }
}

private struct PullRequestTitleEditor: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let refresh: () -> Void
    @State private var metadata: GitHubPullRequestMetadata?
    @State private var draft: PullRequestTextDraft?
    @State private var saving = false
    @State private var error: String?
    @State private var savedTitle: String?
    @State private var visible = false
    @FocusState private var focused: Bool

    private var title: String { savedTitle ?? metadata?.title ?? details.pullRequest.title }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let draft {
                TextField("Pull request title", text: Binding(
                    get: { self.draft?.text ?? "" },
                    set: { self.draft?.text = $0 }
                ))
                .textFieldStyle(T3TextFieldStyle())
                .focused($focused)
                .accessibilityIdentifier("pr-title-editor")
                .disabled(saving)
                .onSubmit { save(draft) }
                .onExitCommand { cancel() }
                HStack {
                    Spacer()
                    Button("Cancel", action: cancel)
                    Button("Save") { save(draft) }
                        .disabled(draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("pr-title-save")
                    if saving { ProgressView().controlSize(.small) }
                }
                .buttonStyle(T3SmallButtonStyle())
                .disabled(saving)
            } else {
                HStack(spacing: 6) {
                    Text(verbatim: "#\(details.reference.number) \(title)")
                        .t3Font(.title3, weight: .semibold)
                        .lineLimit(1)
                        .help(title)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("pr-detail-title")
                    if metadata?.canEdit == true {
                        PullRequestOverviewEditButton(label: "Edit title", id: "pr-edit-title") {
                            draft = PullRequestTextDraft(text: title)
                            focused = true
                        }
                    }
                }
            }
            if let error {
                Text(verbatim: error).foregroundStyle(.red).t3Font(.caption)
                    .accessibilityIdentifier("pr-title-error")
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task(id: details.pullRequest.title) {
            let loaded = try? await reader.pullRequestMetadata(for: details.reference)
            guard !Task.isCancelled else { return }
            metadata = loaded
            savedTitle = nil
        }
    }

    private func cancel() {
        guard !saving else { return }
        draft = nil
        error = nil
    }

    private func save(_ draft: PullRequestTextDraft) {
        let next = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.isEmpty, !saving, metadata?.canEdit == true else { return }
        guard draft.original != next else { cancel(); return }
        saving = true
        error = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await reader.changePullRequestMetadata(.title(from: draft.original, to: next), for: details.reference)
                savedTitle = next
                self.draft = nil
                if visible { refresh() }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct PullRequestOverviewView: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let refresh: () -> Void

    var body: some View {
        PullRequestOverviewContent(reader: reader, details: details, refresh: refresh)
            .id(details.reference)
    }
}

private struct PullRequestOverviewContent: View {
    private struct Snapshot: Equatable {
        let title: String
        let body: String
        let base: String
        let headOID: String
        let retry: Int
    }

    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let refresh: () -> Void
    @State private var metadata: GitHubPullRequestMetadata?
    @State private var loadError: String?
    @State private var writeError: String?
    @State private var retry = 0
    @State private var picker: GitHubPullRequestMetadataPicker?
    @State private var draft: PullRequestTextDraft?
    @State private var preview = false
    @State private var saving = false
    @State private var visible = false
    @FocusState private var bodyFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes

    private var palette: T3Palette { T3Palette(colorScheme, themes) }
    private var description: String { metadata?.body ?? details.body }
    private var base: String { metadata?.baseRef ?? details.baseRef }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                attribution
                branchRow
                if let metadata {
                    reviewerRow(metadata)
                    labelRow(metadata)
                } else if let loadError {
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: loadError).foregroundStyle(.secondary)
                        Button("Retry") { retry += 1 }.buttonStyle(T3SmallButtonStyle())
                    }
                    .t3Font(.callout)
                    .accessibilityIdentifier("pr-metadata-error")
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading pull request metadata")
                }
            }
            Divider()
            HStack(spacing: 6) {
                Text("Description").t3Font(.headline).accessibilityAddTraits(.isHeader)
                if metadata?.canEdit == true && draft == nil {
                    PullRequestOverviewEditButton(label: "Edit description", id: "pr-edit-description") {
                        draft = PullRequestTextDraft(text: description)
                        preview = false
                        bodyFocused = true
                    }
                    .disabled(saving)
                }
            }
            if draft != nil {
                descriptionEditor
            } else {
                renderedDescription(description, canToggleTasks: metadata?.canEdit == true && !saving)
                    .accessibilityIdentifier("pr-detail-description")
            }
            if saving {
                ProgressView().controlSize(.small).accessibilityLabel("Saving changes")
            }
            if let writeError {
                Text(verbatim: writeError).foregroundStyle(.red).t3Font(.callout)
                    .accessibilityIdentifier("pr-metadata-write-error")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task(id: Snapshot(title: details.pullRequest.title, body: details.body, base: details.baseRef,
                           headOID: details.headOID, retry: retry)) {
            await load()
        }
    }

    private var attribution: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                authorAndTime
                diffStats
            }
            VStack(alignment: .leading, spacing: 4) {
                authorAndTime
                diffStats
            }
        }
        .t3Font(.callout)
    }

    @ViewBuilder
    private var authorAndTime: some View {
        HStack(spacing: 6) {
            if let author = metadata?.author ?? details.pullRequest.author?.login, !author.isEmpty {
                Label("@\(author)", systemImage: "person.circle")
            }
            if let date = metadata?.createdAt {
                Text(date, format: .dateTime.month().day().year())
                    .help(date.formatted(date: .long, time: .shortened))
            }
        }
        .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var diffStats: some View {
        if let metadata {
            HStack(spacing: 6) {
                Text("Files changed (\(metadata.changedFiles))")
                    .foregroundStyle(.secondary)
                Text(verbatim: "+\(metadata.additions.formatted())").foregroundStyle(palette.success)
                Text(verbatim: "−\(metadata.deletions.formatted())").foregroundStyle(palette.destructiveForeground)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("pr-diff-stats")
        }
    }

    private var branchRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            branch(details.headRef)
            Image(systemName: "arrow.right")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            branch(base).accessibilityIdentifier("pr-base-branch")
            if metadata?.canChangeBase == true {
                editPicker(.base, label: "Edit base branch")
            }
        }
        .t3Font(.callout)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pull request branches")
    }

    private func branch(_ ref: String) -> some View {
        Text(verbatim: ref)
            .t3Font(.callout, design: .monospaced)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(ref)
            .textSelection(.enabled)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
    }

    private func reviewerRow(_ metadata: GitHubPullRequestMetadata) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Label("Reviewers", systemImage: "person.2").t3Font(.callout, weight: .medium)
                if metadata.canRequestReview { editPicker(.reviewers, label: "Edit reviewers") }
            }
            if metadata.reviewers.isEmpty && metadata.reviews.isEmpty {
                Text("No reviewers").foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        ForEach(metadata.reviewers, id: \.self) { reviewer in
                            badge(icon: "hourglass", name: "@\(reviewer.name)", color: .secondary)
                                .accessibilityValue("Review requested")
                        }
                        ForEach(Array(metadata.reviews.enumerated()), id: \.offset) { _, review in
                            if let login = review.author?.login,
                               !metadata.reviewers.contains(.user(login: login)) {
                                reviewBadge(review.state, login: login)
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .accessibilityIdentifier("pr-requested-reviewers")
            }
        }
        .t3Font(.callout)
    }

    private func labelRow(_ metadata: GitHubPullRequestMetadata) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Label("Labels", systemImage: "tag").t3Font(.callout, weight: .medium)
                if metadata.canLabel { editPicker(.labels, label: "Edit labels") }
            }
            if metadata.labels.isEmpty {
                Text("No labels").foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 5) {
                        ForEach(metadata.labels, id: \.name) { label in
                            badge(icon: "circle.fill", name: label.name, color: label.displayColor ?? .secondary)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .accessibilityIdentifier("pr-applied-labels")
            }
        }
        .t3Font(.callout)
    }

    private func badge(icon: String, name: String, color: Color) -> some View {
        Label {
            Text(verbatim: name)
        } icon: {
            Image(systemName: icon).foregroundStyle(color).accessibilityHidden(true)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(.secondary.opacity(0.12), in: Capsule())
    }

    @ViewBuilder
    private func reviewBadge(_ state: GitHubPullRequestMetadata.Review.Outcome, login: String) -> some View {
        let name = "@\(login)"
        switch state {
        case .approved:
            badge(icon: "checkmark", name: name, color: palette.success).accessibilityValue("Approved")
        case .changesRequested:
            badge(icon: "exclamationmark", name: name, color: palette.warning).accessibilityValue("Changes requested")
        case .commented:
            badge(icon: "bubble", name: name, color: .secondary).accessibilityValue("Commented")
        case .dismissed, .pending:
            EmptyView()
        }
    }

    private func editPicker(_ kind: GitHubPullRequestMetadataPicker, label: LocalizedStringKey) -> some View {
        PullRequestOverviewEditButton(label: label, id: "pr-edit-\(kind.rawValue)") { picker = kind }
            .disabled(saving)
            .popover(isPresented: Binding(
                get: { picker == kind },
                set: { if !$0, picker == kind { picker = nil } }
            )) {
                if let metadata {
                    PullRequestOverviewPicker(reader: reader, reference: details.reference, kind: kind, metadata: metadata) {
                        picker = nil
                        write($0)
                    }
                }
            }
    }

    private func renderedDescription(_ text: String, canToggleTasks: Bool = false) -> some View {
        Group {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("No description").t3Font(.callout).foregroundStyle(.secondary)
            } else {
                PullRequestMarkdown(text: text, baseURL: details.url, revision: details.markdownRevision, reader: reader,
                                    onTaskChange: canToggleTasks ? { task, checked in
                    guard metadata?.canEdit == true, draft == nil, !saving,
                          let updated = task.settingChecked(checked, in: description, expected: text) else { return }
                    write(.description(from: text, to: updated))
                } : nil)
            }
        }
    }

    private var descriptionEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            T3SegmentedControl("Markdown editor mode", selection: $preview,
                               options: [(false, "Write", nil), (true, "Preview", nil)], nativeAccessibility: true)
                .accessibilityIdentifier("pr-description-mode")
                .disabled(saving)
            if preview {
                renderedDescription(draft?.text ?? "")
                    .accessibilityIdentifier("pr-description-preview")
            } else {
                TextEditor(text: Binding(get: { draft?.text ?? "" }, set: { draft?.text = $0 }))
                    .t3CodeFont()
                    .frame(height: 120)
                    .border(.secondary.opacity(0.25))
                    .focused($bodyFocused)
                    .accessibilityLabel("Description")
                    .accessibilityIdentifier("pr-description-editor")
                    .disabled(saving)
                    .onExitCommand(perform: cancelEditing)
            }
            HStack {
                Button("Save") {
                    guard let draft else { return }
                    if draft.original == draft.text {
                        cancelEditing()
                    } else {
                        write(.description(from: draft.original, to: draft.text))
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(metadata?.canEdit != true)
                .accessibilityIdentifier("pr-description-save")
                Button("Cancel", action: cancelEditing)
                    .accessibilityIdentifier("pr-description-cancel")
            }
            .buttonStyle(T3SmallButtonStyle())
            .disabled(saving)
        }
    }

    private func cancelEditing() {
        guard !saving else { return }
        draft = nil
        writeError = nil
    }

    private func load() async {
        do {
            let latest = try await reader.pullRequestMetadata(for: details.reference)
            guard !Task.isCancelled else { return }
            metadata = latest
            loadError = nil
        } catch {
            guard !Task.isCancelled else { return }
            metadata = nil
            loadError = error.localizedDescription
        }
    }

    private func write(_ change: GitHubPullRequestMetadataChange) {
        guard !saving else { return }
        saving = true
        writeError = nil
        Task { @MainActor in
            defer { saving = false }
            do {
                try await reader.changePullRequestMetadata(change, for: details.reference)
                if case .description = change { draft = nil }
                await load()
                if visible { refresh() }
            } catch {
                writeError = error.localizedDescription
            }
        }
    }
}

private struct PullRequestTextDraft {
    let original: String
    var text: String

    init(text: String) {
        original = text
        self.text = text
    }
}

private struct PullRequestOverviewEditButton: View {
    let label: LocalizedStringKey
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: "pencil") }
            .buttonStyle(T3IconButtonStyle(size: 22))
            .help(Text(label))
            .accessibilityLabel(Text(label))
            .accessibilityIdentifier(id)
    }
}

private struct PullRequestOverviewPicker: View {
    private struct Request: Equatable {
        let search: String
        let retry: Int
    }

    let reader: GitHubReader
    let reference: GitHubPullRequestReference
    let kind: GitHubPullRequestMetadataPicker
    let metadata: GitHubPullRequestMetadata
    let choose: (GitHubPullRequestMetadataChange) -> Void
    @State private var text = ""
    @State private var retry = 0
    @State private var loaded: (Request, Result<GitHubPullRequestMetadataCandidates, Error>)?
    @FocusState private var focused: Bool

    private var searchLabel: LocalizedStringKey {
        switch kind {
        case .base: "Search branches"
        case .labels: "Search labels"
        case .reviewers: "Search reviewers"
        }
    }

    var body: some View {
        let query = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        let request = Request(search: query, retry: retry)
        let result = loaded?.0 == request ? loaded?.1 : nil
        let hosted = result.flatMap { try? $0.get() }
        let values = candidates(hosted, matching: request.search)
        VStack(alignment: .leading, spacing: 8) {
            TextField(searchLabel, text: $text)
                .textFieldStyle(T3TextFieldStyle())
                .focused($focused)
                .accessibilityIdentifier("pr-\(kind.rawValue)-search")
            if !values.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(values) { value in
                            option(value)
                        }
                    }
                }
            }
            switch result {
            case .none:
                ProgressView().controlSize(.small).accessibilityLabel("Loading choices")
            case .success(let page):
                if values.isEmpty {
                    Text("No matching choices").foregroundStyle(.secondary)
                }
                if page.hasMore {
                    Text("Type to narrow results").foregroundStyle(.secondary)
                }
            case .failure(let error):
                Text(verbatim: error.localizedDescription).foregroundStyle(.secondary)
                Button("Retry") { retry += 1 }.buttonStyle(T3SmallButtonStyle())
            }
            Spacer(minLength: 0)
        }
        .t3Font(.callout)
        .padding(12)
        .frame(width: 280, height: 270, alignment: .topLeading)
        .accessibilityIdentifier("pr-\(kind.rawValue)-choices")
        .submitScope()
        .defaultFocus($focused, true)
        .task(id: request) { await load(request) }
    }

    private func candidates(
        _ result: GitHubPullRequestMetadataCandidates?, matching text: String
    ) -> [GitHubPullRequestMetadataCandidate] {
        let selected: [GitHubPullRequestMetadataCandidate]
        switch kind {
        case .base: selected = [.branch(metadata.baseRef)]
        case .labels: selected = metadata.labels.map(GitHubPullRequestMetadataCandidate.label)
        case .reviewers: selected = metadata.reviewers.map { .reviewer($0, displayName: nil) }
        }
        var seen: Set<String> = []
        let matching = selected.filter { text.isEmpty || $0.name.localizedCaseInsensitiveContains(text) }
        return (matching + (result?.values ?? [])).filter { candidate in
            if case .reviewer(.user(let login), _) = candidate,
               login.caseInsensitiveCompare(metadata.author ?? "") == .orderedSame { return false }
            return seen.insert(candidate.id).inserted
        }
    }

    private func option(_ candidate: GitHubPullRequestMetadataCandidate) -> some View {
        let selected: Bool
        let change: GitHubPullRequestMetadataChange
        switch candidate {
        case .branch(let branch):
            selected = branch == metadata.baseRef
            change = .base(from: metadata.baseRef, to: branch)
        case .label(let label):
            selected = metadata.labels.contains { $0.name.caseInsensitiveCompare(label.name) == .orderedSame }
            change = .label(label.name, applied: !selected)
        case .reviewer(let reviewer, _):
            selected = metadata.reviewers.contains(reviewer)
            change = .reviewer(reviewer, requested: !selected)
        }

        return Button { choose(change) } label: {
            HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                if case .label(let label) = candidate, let color = label.displayColor {
                    Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: candidate.name).lineLimit(1)
                    if case .reviewer(_, let displayName?) = candidate,
                       displayName.caseInsensitiveCompare(candidate.name) != .orderedSame {
                        Text(verbatim: displayName).lineLimit(1).foregroundStyle(.secondary)
                    }
                }
                .help(candidate.name)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(kind == .base && selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("pr-\(kind.rawValue)-option-\(candidate.name)")
    }

    private func load(_ request: Request) async {
        do {
            if !request.search.isEmpty { try await Task.sleep(for: .milliseconds(250)) }
            let candidates = try await reader.pullRequestMetadataCandidates(kind, matching: request.search, for: reference)
            guard !Task.isCancelled else { return }
            loaded = (request, .success(candidates))
        } catch {
            guard !Task.isCancelled else { return }
            loaded = (request, .failure(error))
        }
    }
}

private extension GitHubPullRequestMetadata.Label {
    var displayColor: Color? {
        guard let color, color.count == 6, let rgb = UInt32(color, radix: 16) else { return nil }
        return Color(hex: rgb)
    }
}

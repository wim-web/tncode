import SwiftUI

struct PullRequestOverviewTitle: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let refresh: () -> Void
    let metadata: GitHubPullRequestMetadata?
    @State private var draft: PullRequestTextDraft?
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focused: Bool

    private var title: String { metadata?.title ?? details.pullRequest.title }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewTitle.body")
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
                    Text(verbatim: title)
                        .t3Font(size: 16, weight: .semibold)
                        .lineLimit(1)
                        .help(title)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("pr-detail-title")
                        .frame(maxWidth: .infinity, alignment: .leading)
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
                self.draft = nil
                refresh()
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
    let metadata: GitHubPullRequestMetadata?
    let error: String?
    let retry: () -> Void
    @Binding var descriptionExpanded: Bool

    @State private var draft: PullRequestTextDraft?
    @State private var preview = false
    @State private var saving = false
    @FocusState private var bodyFocused: Bool
    @Environment(\.toasts) private var toasts
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes

    private var palette: T3Palette { T3Palette(colorScheme, themes) }
    private var description: String { metadata?.body ?? details.body }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewView.body")
        VStack(alignment: .leading, spacing: 0) {
            if let metadata {
                VStack(alignment: .leading, spacing: 8) {
                    reviewerRow(metadata)
                    labelRow(metadata)
                }
                .padding(.top, 10)
                .padding(.bottom, 4)
            } else if let error {
                HStack {
                    Text(verbatim: error).foregroundStyle(palette.mutedForeground)
                    Button("Retry", action: retry).buttonStyle(T3SmallButtonStyle(kind: .ghost, height: 24))
                }
                .t3Font(size: 12)
                .padding(.top, 10)
                .accessibilityIdentifier("pr-metadata-error")
            }
            PullRequestSummarySection("Description", id: "pr-description-section", isExpanded: $descriptionExpanded) {
                if draft != nil {
                    descriptionEditor
                } else {
                    renderedDescription(description, canToggleTasks: metadata?.canEdit == true && !saving)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("pr-detail-description")
                }
                if saving {
                    ProgressView().controlSize(.small).accessibilityLabel("Saving changes")
                }
            }
            .overlay(alignment: .topTrailing) {
                if metadata?.canEdit == true && draft == nil {
                    PullRequestOverviewEditButton(label: "Edit description", id: "pr-edit-description") {
                        descriptionExpanded = true
                        draft = PullRequestTextDraft(text: description)
                        preview = false
                        bodyFocused = true
                    }
                    .disabled(saving)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reviewerRow(_ metadata: GitHubPullRequestMetadata) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewView.reviewerRow")
        return metadataRow("Reviewers", icon: "person.2") {
            HStack(spacing: 5) {
                if metadata.reviewers.isEmpty && metadata.reviews.isEmpty {
                    Text("None").foregroundStyle(palette.mutedForeground)
                } else {
                    ScrollView(.horizontal) {
                        HStack(spacing: 2) {
                            ForEach(metadata.reviewers, id: \.self) { reviewer in
                                PullRequestAvatar(login: reviewer.name)
                                    .accessibilityValue("Review requested")
                                    .help(reviewer.name)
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
                if metadata.canRequestReview { editPicker(.reviewers, label: "Edit reviewers") }
            }
        }
    }

    private func labelRow(_ metadata: GitHubPullRequestMetadata) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewView.labelRow")
        return metadataRow("Labels", icon: "tag") {
            HStack(spacing: 5) {
                if metadata.labels.isEmpty {
                    Text("None").foregroundStyle(palette.mutedForeground)
                } else {
                    ScrollView(.horizontal) {
                        HStack(spacing: 4) {
                            ForEach(metadata.labels, id: \.name) { label in
                                GitHubLabelBadge(label: label)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                    .accessibilityIdentifier("pr-applied-labels")
                }
                if metadata.canLabel { editPicker(.labels, label: "Edit labels") }
            }
        }
    }

    private func metadataRow<Content: View>(
        _ label: LocalizedStringKey, icon: String, @ViewBuilder content: () -> Content
    ) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewView.metadataRow")
        return HStack(spacing: 8) {
            Label(label, systemImage: icon)
                .foregroundStyle(palette.mutedForeground)
                .frame(minWidth: 96, alignment: .leading)
                .fixedSize()
            content()
        }
        .t3Font(size: 12)
        .frame(minHeight: 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reviewBadge(_ outcome: GitHubPullRequestMetadata.Review.Outcome, login: String) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewView.reviewBadge")
        let presentation: (LucideGlyph, Color, String) = switch outcome {
        case .approved: (.circleCheck, palette.success, String(localized: "Approved"))
        case .changesRequested: (.circleAlert, palette.destructiveForeground, String(localized: "Changes requested"))
        case .commented: (.messageSquare, palette.mutedForeground, String(localized: "Commented"))
        case .dismissed, .pending: (.circleDot, palette.mutedForeground, "")
        }
        return PullRequestAvatar(login: login)
            .overlay { Circle().strokeBorder(presentation.1) }
            .overlay(alignment: .bottomTrailing) {
                LucideIcon(presentation.0, size: 8)
                    .foregroundStyle(presentation.1)
                    .background(palette.canvas, in: Circle())
                    .offset(x: 2, y: 1)
            }
            .padding(.trailing, 3)
            .help("\(login) · \(presentation.2)")
            .accessibilityValue(presentation.2)
    }

    @ViewBuilder private func editPicker(_ kind: GitHubPullRequestMetadataPicker, label: LocalizedStringKey) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewView.editPicker")
        if let metadata {
            PullRequestMetadataPickerButton(reader: reader, details: details, kind: kind, metadata: metadata,
                                            label: label, refresh: refresh)
                .disabled(saving)
        }
    }

    private func renderedDescription(_ text: String, canToggleTasks: Bool = false) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewView.renderedDescription")
        return Group {
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("No description").italic().t3Font(size: 12).foregroundStyle(palette.mutedForeground)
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
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewView.descriptionEditor")
        return VStack(alignment: .leading, spacing: 8) {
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
    }

    private func write(_ change: GitHubPullRequestMetadataChange) {
        guard !saving else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                try await reader.changePullRequestMetadata(change, for: details.reference)
                if case .description = change { draft = nil }
                refresh()
            } catch {
                change.showFailure(error, in: toasts)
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
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewEditButton.body")
        Button(action: action) { LucideIcon(.pencil, size: 12) }
            .buttonStyle(T3IconButtonStyle(size: 20))
            .help(Text(label))
            .accessibilityLabel(Text(label))
            .accessibilityIdentifier(id)
    }
}

struct PullRequestMetadataPickerButton: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let kind: GitHubPullRequestMetadataPicker
    let metadata: GitHubPullRequestMetadata
    let label: LocalizedStringKey
    let refresh: () -> Void
    @State private var presented = false
    @State private var saving = false
    @State private var error: String?
    @Environment(\.toasts) private var toasts

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestMetadataPickerButton.body")
        Button { presented = true } label: {
            LucideIcon(kind == .base ? .pencil : .plus, size: 12)
        }
        .buttonStyle(T3IconButtonStyle(size: 20))
        .disabled(saving)
        .help(Text(label))
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier("pr-edit-\(kind.rawValue)")
        .popover(isPresented: $presented) {
            PullRequestOverviewPicker(reader: reader, reference: details.reference, kind: kind, metadata: metadata) { change in
                presented = false
                saving = true
                Task { @MainActor in
                    defer { saving = false }
                    do {
                        try await reader.changePullRequestMetadata(change, for: details.reference)
                        refresh()
                    } catch {
                        if case .base = change { self.error = error.localizedDescription }
                        else { change.showFailure(error, in: toasts) }
                    }
                }
            }
        }
        .alert(Text(label), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            if let error { Text(verbatim: error) }
        }
    }
}

struct PullRequestSummarySection<Content: View>: View {
    let title: LocalizedStringKey
    let id: String
    @Binding var isExpanded: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    @ViewBuilder let content: () -> Content

    init(_ title: LocalizedStringKey, id: String, isExpanded: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.id = id
        _isExpanded = isExpanded
        self.content = content
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestSummarySection.body")
        VStack(alignment: .leading, spacing: 0) {
            Button { isExpanded.toggle() } label: {
                HStack(spacing: 6) {
                    Text(title).t3Font(size: 12, weight: .medium)
                    LucideIcon(isExpanded ? .chevronDown : .chevronRight, size: 12).opacity(0.6)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(T3Palette(colorScheme, themes).mutedForeground)
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(isExpanded ? Text("Expanded") : Text("Collapsed"))
            .accessibilityIdentifier(id)
            if isExpanded {
                VStack(alignment: .leading, spacing: 6, content: content)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 8)
            }
        }
    }
}

struct PullRequestAvatar: View {
    let login: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestAvatar.body")
        let palette = T3Palette(colorScheme, themes)
        Text(verbatim: String(login.prefix(1)).uppercased())
            .t3Font(size: 9, weight: .semibold)
            .foregroundStyle(palette.mutedForeground)
            .frame(width: 18, height: 18)
            .background(palette.accentFill, in: Circle())
            .accessibilityLabel(Text(verbatim: login))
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
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewPicker.body")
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
        let _ = DiagnosticActivity.shared.count("PullRequestOverviewPicker.option")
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

struct GitHubLabelBadge: View {
    let label: GitHubPullRequestMetadata.Label
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitHubLabelBadge.body")
        let color = label.displayColor ?? T3Palette(colorScheme, themes).mutedForeground
        Text(verbatim: label.name)
            .lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(color.opacity(0.3)) }
            .help(label.name)
    }
}

private extension GitHubPullRequestMetadata.Label {
    var displayColor: Color? {
        guard let color, color.count == 6, let rgb = UInt32(color, radix: 16) else { return nil }
        return Color(hex: rgb)
    }
}

extension GitHubPullRequestMetadataChange {
    /// T3 Code's toast when the host refuses a pull request change; a base change keeps its alert, as T3 Code has
    /// no toast for it.
    @MainActor
    func showFailure(_ error: Error, in toasts: ToastCenter?) {
        let triage = String(localized: "The host refused it. Check that you have triage access on this repository.")
        let write = String(localized: "The host refused it. Check that you have write access on this repository, and that they still have access to it.")
        switch self {
        case .title:
            toasts?.add(.error, title: String(localized: "The title could not be saved"),
                        description: String(localized: "The host refused the new title."))
        case .description:
            toasts?.add(.error, title: String(localized: "Could not save the description"))
        case .label(let name, let applied):
            toasts?.add(.error, title: applied ? String(localized: "Could not put \(name) on")
                            : String(localized: "Could not take \(name) off"), description: triage)
        case .reviewer(let reviewer, let requested):
            toasts?.add(.error, title: requested ? String(localized: "Could not ask \(reviewer.name) for a review")
                            : String(localized: "Could not take back the review request to \(reviewer.name)"),
                        description: write)
        case .base:
            toasts?.error(String(localized: "Action failed"), error)
        }
    }
}

import SwiftUI

struct ThreadLinkedItemsView: View {
    private enum Selection: Hashable {
        case pullRequest(GitHubPullRequestReference)
        case issue(GitHubIssueReference)
    }

    @ObservedObject var workspace: WorkspaceModel
    let scope: ThreadGitHubScope
    let reader: GitHubReader
    let pasteboard: NSPasteboard
    let issueSelectionIsCurrent: @MainActor () -> Bool
    let onLink: (ThreadGitHubLinkRequest) -> Void
    @Environment(\.openURL) private var openURL
    @State private var selection: Selection?
    @State private var selectionRevision = UUID()
    @State private var error: String?
    @State private var watchRequests: Set<GitHubPullRequestReference> = []

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadLinkedItemsView.body")
        let thread = workspace.gitHubScope == scope ? workspace.conversation : nil
        let pullRequests = workspace.selectedPullRequestLinks(in: scope)
        let discovery = workspace.pullRequestDiscoveryRequest(in: scope)
        let canWatch = workspace.canStartPullRequestWatch(in: scope)
        let issues = thread?.issueLinks ?? []
        VStack(spacing: 0) {
            HStack {
                Text("Linked items").t3Font(.headline)
                Spacer()
                Button { onLink(.issue(nil)) } label: {
                    Label("Link issue", systemImage: "plus")
                }
                .disabled(!scope.canReadRepository)
                .accessibilityIdentifier("linked-issue-add")
                Button { onLink(.pullRequest) } label: {
                    Label("Link pull request", systemImage: "plus")
                }
                .disabled(thread?.archived != false)
                .accessibilityIdentifier("linked-pr-add")
            }
            .padding(16)
            Divider()
            if let error {
                Text(error)
                    .foregroundStyle(.red)
                    .padding(8)
                    .accessibilityIdentifier("linked-pr-error")
            }
            if pullRequests.isEmpty && issues.isEmpty {
                Text("No linked pull requests or issues")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("linked-pr-empty")
            } else {
                HStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            if !issues.isEmpty {
                                sectionHeading("Issues")
                                ForEach(issues) { issueRow($0) }
                            }
                            if !pullRequests.isEmpty {
                                if !issues.isEmpty { sectionHeading("Pull requests") }
                                ForEach(pullRequests) { pullRequestRow($0, canWatch: canWatch, archived: thread?.archived == true) }
                            }
                        }
                        .padding(4)
                    }
                    .frame(width: 250, alignment: .leading)
                    Divider()
                    switch selection {
                    case .pullRequest(let reference) where pullRequests.contains(where: { $0.id == reference }):
                        PullRequestDetailsView(reader: reader, reference: reference,
                                               panel: workspace.pullRequestPanels.session(for: reference, in: scope))
                            .id(reference)
                    case .issue(let reference) where issues.contains(where: { $0.id == reference }):
                        issueDetails(reference)
                            .id(reference)
                    default:
                        Text("Select a linked item")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("linked-items")
        .task(id: discovery) {
            if let discovery { await workspace.discoverSelectedPullRequests(discovery) }
            guard !Task.isCancelled else { return }
            await workspace.loadSelectedPullRequestStatuses(in: scope)
        }
    }

    private func sectionHeading(_ title: String) -> some View {
        let _ = DiagnosticActivity.shared.count("ThreadLinkedItemsView.sectionHeading")
        return Text(localized: title)
            .t3Font(.caption, weight: .semibold)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.top, 6)
    }

    private func issueRow(_ link: ThreadIssueLink) -> some View {
        let _ = DiagnosticActivity.shared.count("ThreadLinkedItemsView.issueRow")
        let reference = link.reference
        let selected = selection == .issue(reference)
        return Button { select(.issue(reference)) } label: {
            let title = workspace.gitHubIssueSessions.editedTitles[reference] ?? link.title
            rowLabel(title, repository: reference.repository, number: reference.number)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("linked-issue-row-\(reference.repository.slug)-\(reference.number)")
        .padding(8)
        .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private func issueDetails(_ reference: GitHubIssueReference) -> some View {
        let _ = DiagnosticActivity.shared.count("ThreadLinkedItemsView.issueDetails")
        let revision = selectionRevision
        return VStack(spacing: 0) {
            HStack {
                Text(verbatim: reference.repository.slug)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Copy link") { copy(reference.url.absoluteString) }
                    .accessibilityIdentifier("linked-issue-copy-link")
                Button("Unlink from thread") {
                    unlink(.issue(reference)) { try workspace.unlinkIssue(reference, in: scope) }
                }
                .accessibilityIdentifier("linked-issue-unlink")
            }
            .padding(12)
            Divider()
            IssueDetailsView(number: reference.number, reader: reader,
                             session: workspace.gitHubIssueSessions.session(for: reference),
                             localSelectionIsCurrent: {
                                 issueSelectionIsCurrent() && selectionRevision == revision && selection == .issue(reference)
                                     && workspace.conversation?.issueLinks.contains(where: { $0.id == reference }) == true
                             }) {
                try await reader.linkedIssueDetails(for: reference)
            }
        }
    }

    private func pullRequestRow(_ link: ThreadPullRequestLink, canWatch: Bool, archived: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("ThreadLinkedItemsView.pullRequestRow")
        let reference = link.reference
        let identifier = "\(reference.repository.slug)-\(reference.number)"
        let selected = selection == .pullRequest(reference)
        let status = workspace.pullRequestStatus(for: link)
        let watching = workspace.isWatchingPullRequest(reference, in: scope)
        return HStack(spacing: 6) {
            Button { select(.pullRequest(reference)) } label: {
                let badges = ThreadPullRequestBadges(status: status, watching: watching)
                HStack(spacing: 6) {
                    badges.stateIcon
                    rowLabel(status.snapshot?.title ?? link.title, repository: reference.repository, number: reference.number,
                             source: link.source?.label, stack: link.stackPosition)
                    badges
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("linked-pr-row-\(identifier)")

            T3MenuButton(placement: T3PopupPlacement(align: .end), items: {
                var items: [T3MenuItem] = [.item("Open on GitHub", icon: .lucide(.arrowUpRight), identifier: "linked-pr-open") {
                    openURL(reference.url)
                 },
                 .item("Copy link", icon: .lucide(.link), identifier: "linked-pr-copy-link") {
                    copy(reference.url.absoluteString)
                 },
                 .item("Copy PR number", icon: .lucide(.copy), identifier: "linked-pr-copy-number") {
                    copy("#\(reference.number)")
                 }]
                if !archived {
                    items.append(.separator)
                    if watching || (canWatch && status.snapshot?.state != .merged && status.snapshot?.state != .closed) {
                        items.append(.item(watching ? "Stop watching" : "Watch for changes",
                                           disabled: watchRequests.contains(reference),
                                           identifier: watching ? "linked-pr-unwatch" : "linked-pr-watch") {
                            setWatching(!watching, reference: reference)
                        })
                    }
                    items.append(.item(link.canDismiss ? "Dismiss from thread" : "Unlink from thread",
                                       identifier: "linked-pr-unlink") {
                        unlink(.pullRequest(reference)) { try workspace.unlinkPullRequest(reference, in: scope) }
                    })
                }
                return items
            }) { _ in
                LucideIcon(.ellipsis, size: 16)
            }
            .buttonStyle(T3IconButtonStyle())
            .fixedSize()
            .accessibilityLabel("Actions for \(reference.repository.slug) #\(reference.number)")
            .accessibilityIdentifier("linked-pr-actions-\(identifier)")
        }
        .padding(8)
        .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private func rowLabel(_ title: String, repository: GitHubRepository, number: Int, source: String? = nil,
                          stack: ThreadPullRequestLink.StackPosition? = nil) -> some View {
        let _ = DiagnosticActivity.shared.count("ThreadLinkedItemsView.rowLabel")
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title)
                .t3Font(.callout, weight: .medium)
                .lineLimit(2)
            Text(verbatim: "\(repository.slug) #\(number)")
                .t3Font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let source {
                Text(verbatim: source)
                    .t3Font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let stack {
                Text("Stack #\(stack.number) · \(stack.layer) of \(stack.count)")
                    .t3Font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func copy(_ text: String) {
        pasteboard.clearContents()
        error = pasteboard.setString(text, forType: .string) ? nil : String(localized: "Couldn’t copy to the clipboard.")
    }

    private func setWatching(_ watching: Bool, reference: GitHubPullRequestReference) {
        guard watchRequests.insert(reference).inserted else { return }
        error = nil
        Task {
            defer { watchRequests.remove(reference) }
            do {
                try await workspace.setPullRequestWatching(watching, reference: reference, in: scope)
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Unlinking an issue or a pull request; a failure shows T3 Code's toast.
    private func unlink(_ item: Selection, perform operation: () throws -> Void) {
        do {
            try operation()
            if selection == item { select(nil) }
            error = nil
        } catch {
            let title = switch item {
            case .issue: String(localized: "Could not unlink the issue")
            case .pullRequest: String(localized: "Could not unlink the pull request")
            }
            workspace.toasts.error(title, error)
        }
    }

    private func select(_ item: Selection?) {
        guard selection != item else { return }
        selectionRevision = UUID()
        selection = item
    }
}

enum ThreadGitHubLinkRequest: Identifiable {
    case pullRequest
    case issue(GitHubIssueReference?)

    var kind: GitHubBrowseKind {
        switch self {
        case .pullRequest: .pullRequests
        case .issue: .issues
        }
    }

    var id: GitHubBrowseKind { kind }
}

struct LinkThreadGitHubItemDialog: View {
    private struct Request {
        let id = UUID()
        let input: String
        let repository: GitHubRepository?
    }

    let workspace: WorkspaceModel
    let scope: ThreadGitHubScope
    let link: ThreadGitHubLinkRequest
    @Environment(\.dismiss) private var dismiss
    @FocusState private var referenceFocused: Bool
    @State private var reference = ""
    @State private var request: Request?
    @State private var repository: GitHubRepository?
    @State private var repositoryError: String?
    @State private var retry = 0
    @State private var error: String?

    init(workspace: WorkspaceModel, scope: ThreadGitHubScope, link: ThreadGitHubLinkRequest) {
        self.workspace = workspace
        self.scope = scope
        self.link = link
        if case .issue(let issue) = link { _reference = State(initialValue: issue?.url.absoluteString ?? "") }
    }

    private var prefix: String { "linked-\(link.kind.idPrefix)" }
    private var itemName: String { link.kind.itemName }
    private var fieldLabel: String {
        link.kind == .issues ? String(localized: "Issue URL or number") : String(localized: "Pull request URL or number")
    }
    private var preview: GitHubPullRequestReference? {
        ThreadPullRequestLinkInput(reference)?.reference(in: repository)
    }
    private var canSubmit: Bool {
        if link.kind == .pullRequests { return preview != nil }
        return repository != nil && !reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("LinkThreadGitHubItemDialog.body")
        let work = request
        VStack(alignment: .leading, spacing: 12) {
            Text("Link \(itemName)").t3Font(.title3, weight: .semibold)
            if link.kind == .pullRequests {
                Text("Enter a GitHub pull request URL or a number from this thread’s checkout.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Enter the URL or number of an existing \(itemName) from this thread’s checkout.")
                    .foregroundStyle(.secondary)
            }
            if link.kind == .issues || preview == nil {
                if let repository {
                    Text(verbatim: repository.cliName)
                        .t3Font(.caption, design: .monospaced)
                        .accessibilityIdentifier("\(prefix)-repository")
                } else if let repositoryError {
                    Text(repositoryError)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("\(prefix)-repository-error")
                    if scope.canReadRepository {
                        Button("Retry") { retry += 1 }
                            .accessibilityIdentifier("\(prefix)-repository-retry")
                    }
                } else {
                    ProgressView("Reading checkout…")
                        .controlSize(.small)
                }
            }
            TextField(link.kind == .issues ? "Issue URL or #42" : "Pull request URL or #42", text: $reference)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(fieldLabel)
                .accessibilityIdentifier("\(prefix)-reference")
                .focused($referenceFocused)
                .disabled((link.kind == .issues && repository == nil) || work != nil)
                .onSubmit(submit)
                .onChange(of: reference) { _, _ in error = nil }
            if link.kind == .pullRequests, let preview {
                Text(verbatim: "\(preview.repository.cliName) #\(preview.number)")
                    .t3Font(.caption, design: .monospaced)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("\(prefix)-preview")
            }
            if let error {
                Text(error)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("\(prefix)-link-error")
            }
            HStack {
                if work != nil {
                    ProgressView("Linking…")
                        .controlSize(.small)
                        .accessibilityIdentifier("\(prefix)-linking")
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(work != nil)
                    .accessibilityIdentifier("\(prefix)-cancel")
                Button("Link", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit || work != nil)
                    .accessibilityIdentifier("\(prefix)-submit")
            }
        }
        .padding(20)
        .frame(width: 440)
        .interactiveDismissDisabled(work != nil)
        .task(id: retry) {
            if link.kind == .pullRequests { referenceFocused = true }
            repositoryError = nil
            repository = nil
            guard scope.canReadRepository else {
                repositoryError = String(localized: "Enter the full GitHub pull request URL when the checkout repository is unavailable.")
                return
            }
            do {
                let resolved = try await workspace.gitHubRepository(in: scope)
                guard !Task.isCancelled else { return }
                repository = resolved
                if link.kind == .issues { referenceFocused = true }
            } catch {
                guard !Task.isCancelled else { return }
                repositoryError = error.localizedDescription
            }
        }
        .task(id: work?.id) {
            guard let work, !Task.isCancelled else { return }
            do {
                switch link {
                case .pullRequest:
                    try await workspace.linkPullRequest(work.input, in: scope, repository: work.repository)
                case .issue:
                    if let repository = work.repository {
                        try await workspace.linkIssue(work.input, in: scope, repository: repository)
                    }
                }
                guard !Task.isCancelled else { return }
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                request = nil
                referenceFocused = true
            }
        }
    }

    private func submit() {
        guard request == nil, canSubmit else { return }
        error = nil
        request = Request(input: reference, repository: repository)
    }
}

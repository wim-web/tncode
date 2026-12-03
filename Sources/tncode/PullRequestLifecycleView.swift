import SwiftUI

struct PullRequestLifecycleView: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let allowsSinglePullRequestMerge: Bool
    let refreshRevision: Int
    let compact: Bool
    let refresh: () -> Void
    let lifecycleChanged: (GitHubPullRequestLifecycle?) -> Void

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    @AppStorage("github.pullRequest.mergeMethod.lastSelected") private var lastMergeMethod = GitHubPullRequestMergeMethod.merge
    @AppStorage private var repositoryDefault: String
    @State private var currentMethod: GitHubPullRequestMergeMethod?
    @State private var phase = Phase.loading
    @State private var workflowRuns: Result<[GitHubWorkflowApprovalRun], Error>?
    @State private var confirmation: Confirmation?
    @State private var feedback: Result<GitHubPullRequestActionResult, Error>?
    @State private var isWriting = false
    @State private var visibleReference: GitHubPullRequestReference?
    @State private var standaloneMergeAllowed = false

    init(reader: GitHubReader, details: GitHubPullRequestDetails, allowsSinglePullRequestMerge: Bool,
         refreshRevision: Int = 0, compact: Bool = false, refresh: @escaping () -> Void,
         lifecycleChanged: @escaping (GitHubPullRequestLifecycle?) -> Void = { _ in }) {
        self.reader = reader
        self.details = details
        self.allowsSinglePullRequestMerge = allowsSinglePullRequestMerge
        self.refreshRevision = refreshRevision
        self.compact = compact
        self.refresh = refresh
        self.lifecycleChanged = lifecycleChanged
        _repositoryDefault = AppStorage(wrappedValue: "", "github.pullRequest.mergeMethod.default.\(details.reference.repository.slug)")
    }

    private enum Phase {
        case loading
        case ready(GitHubPullRequestLifecycle)
        case failed(String)
    }

    private struct Request: Hashable {
        let reference: GitHubPullRequestReference
        let directory: String
        let head: String
        let base: String
        let state: String
        let draft: Bool
        let refreshRevision: Int
    }

    private struct Confirmation {
        let action: GitHubPullRequestAction
        let snapshot: GitHubPullRequestLifecycle
        let workflowRuns: [GitHubWorkflowApprovalRun]

        var message: String {
            let ref = snapshot.reference
            let pr = snapshot.pullRequest
            switch action {
            case .merge, .enqueue, .enableAutoMerge:
                return String(localized: "Apply this action to \(ref.repository.slug)#\(ref.number) at commit \(String(pr.headRefOid.prefix(12)))?")
            case .updateBranch:
                return String(localized: "Update \(pr.headRefName) from \(pr.baseRefName) on GitHub?")
            case .deleteBranch:
                let source = pr.headRepository?.nameWithOwner ?? ref.repository.slug
                return String(localized: "Delete the remote branch \(pr.headRefName) from \(source)?")
            case .revert:
                return String(localized: "Create a new pull request to revert \(ref.repository.slug)#\(ref.number)?")
            case .approveWorkflows:
                let source = pr.headRepository?.nameWithOwner ?? ref.repository.slug
                let names = workflowRuns.map { $0.name ?? String(localized: "Workflow run \($0.id)") }.joined(separator: ", ")
                let prompt = String(localized: "Allow workflows from \(source) to run at commit \(String(pr.headRefOid.prefix(12)))?")
                return prompt + "\n" + names
            case .maintainerEdits(true):
                return String(localized: "Allow maintainers to push to \(pr.headRefName) and edit its workflows?")
            default:
                return String(localized: "Apply this action to \(ref.repository.slug)#\(ref.number)?")
            }
        }
    }

    private var request: Request {
        Request(reference: details.reference, directory: reader.directory, head: details.headOID, base: details.baseRef,
                state: details.pullRequest.state, draft: details.pullRequest.isDraft,
                refreshRevision: refreshRevision)
    }

    var body: some View {
        HStack(spacing: 4) {
            if isWriting {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Saving pull request action…")
            } else if let snapshot {
                primaryControl(for: snapshot)
            }
            actionsMenu
        }
        .accessibilityIdentifier("pr-lifecycle")
        .task(id: request) { await load() }
        .onAppear {
            visibleReference = details.reference
            standaloneMergeAllowed = allowsSinglePullRequestMerge
        }
        .onDisappear { visibleReference = nil }
        .onChange(of: details.reference) {
            visibleReference = details.reference
            confirmation = nil
            feedback = nil
            currentMethod = nil
            isWriting = false
        }
        .onChange(of: allowsSinglePullRequestMerge) { standaloneMergeAllowed = allowsSinglePullRequestMerge }
        .t3Dialog(item: $confirmation, width: 460, dismissesOnBackdrop: false) { item in
            T3ConfirmDialogCard(
                title: item.action.label, message: item.message, destructive: item.action == .deleteBranch,
                identifier: "pr-action",
                cancel: { confirmation = nil },
                confirm: {
                    confirmation = nil
                    perform(item)
                }
            )
        }
    }

    private var snapshot: GitHubPullRequestLifecycle? {
        guard case .ready(let value) = phase, value.matches(details) else { return nil }
        return value
    }

    private var palette: T3Palette { T3Palette(colorScheme, themes) }

    private func mergeMethod(for snapshot: GitHubPullRequestLifecycle) -> GitHubPullRequestMergeMethod? {
        .preferred(from: snapshot.repository.mergeMethods, current: currentMethod,
                   repositoryDefault: GitHubPullRequestMergeMethod(rawValue: repositoryDefault), lastSelected: lastMergeMethod)
    }

    private func availableActions(for snapshot: GitHubPullRequestLifecycle) -> [GitHubPullRequestAction] {
        snapshot.actions.filter { allowsSinglePullRequestMerge || !$0.requiresStandalonePullRequest }
    }

    private func primaryAction(for snapshot: GitHubPullRequestLifecycle) -> GitHubPullRequestAction? {
        let method = mergeMethod(for: snapshot)
        let armed = snapshot.pullRequest.autoMergeRequest != nil
        return availableActions(for: snapshot).first {
            switch $0 {
            case .merge(let choice): !armed && choice == method
            case .enableAutoMerge(let choice): choice == method
            case .ready, .enqueue: true
            default: false
            }
        }
    }

    @ViewBuilder private func primaryControl(for snapshot: GitHubPullRequestLifecycle) -> some View {
        if let action = primaryAction(for: snapshot) {
            Button { confirmation = Confirmation(action: action, snapshot: snapshot, workflowRuns: []) } label: {
                HStack(spacing: 5) {
                    LucideIcon(action == .ready ? .gitPullRequestArrow : .gitMerge, size: 14)
                    if !compact { Text(verbatim: action.compactLabel) }
                }
            }
            .buttonStyle(T3SmallButtonStyle(kind: .primary, height: 24))
            .help(action.label)
            .accessibilityLabel(action.label)
            .fixedSize()
        } else if let autoMerge = snapshot.pullRequest.autoMergeRequest {
            let label = String(localized: "Auto-merge enabled · \(autoMerge.mergeMethod.label)")
            HStack(spacing: 5) {
                LucideIcon(.clock, size: 14)
                if !compact { Text(verbatim: label).t3Font(size: 12) }
            }
            .foregroundStyle(palette.info)
            .padding(.horizontal, 5)
            .help(label)
            .accessibilityLabel(label)
            .fixedSize()
        }
    }

    private var actionsMenu: some View {
        Menu {
            if let snapshot {
                Text(verbatim: status(for: snapshot)).accessibilityIdentifier("pr-lifecycle-status")
                let actions = availableActions(for: snapshot)
                let primary = primaryAction(for: snapshot)
                let method = mergeMethod(for: snapshot)
                let runs = (try? workflowRuns?.get()) ?? []
                if !runs.isEmpty { actionButton(.approveWorkflows, on: snapshot, runs: runs) }
                ForEach(actions, id: \.self) { action in
                    switch action {
                    case .merge(let choice), .enableAutoMerge(let choice):
                        if choice == method && action != primary { actionButton(action, on: snapshot) }
                    default:
                        if action != primary { actionButton(action, on: snapshot) }
                    }
                }
                if allowsSinglePullRequestMerge, snapshot.repository.canWrite, snapshot.pullRequest.isOpen,
                   !snapshot.pullRequest.isMergeQueueEnabled, !snapshot.repository.mergeMethods.isEmpty {
                    if snapshot.repository.mergeMethods.count > 1, let method {
                        Picker("Merge method", selection: Binding(
                            get: { method },
                            set: { currentMethod = $0; lastMergeMethod = $0 }
                        )) {
                            ForEach(snapshot.repository.mergeMethods, id: \.self) { Text($0.label).tag($0) }
                        }
                    }
                    Picker("Repository default merge method", selection: $repositoryDefault) {
                        Text("Last selected merge method").tag("")
                        ForEach(snapshot.repository.mergeMethods, id: \.self) { Text($0.label).tag($0.rawValue) }
                    }
                }
                if case .failure(let error) = workflowRuns {
                    Text("Couldn’t check workflow approvals. \(error.localizedDescription)")
                }
                Divider()
            } else if case .failed(let message) = phase {
                Text(verbatim: message)
            }
            if let feedback { actionFeedback(feedback) }
            Button("Refresh pull request", action: reloadDetails)
                .accessibilityIdentifier("pr-detail-refresh")
            Button("Copy PR number") { copy("#\(details.reference.number)") }
            Button("Copy link") { copy(details.url.absoluteString) }
            Button("Copy checkout command") { copy(details.checkoutCommand) }
            Button("Open on GitHub") { openURL(details.url) }
        } label: {
            LucideIcon(.ellipsis, size: 14)
                .foregroundStyle(palette.mutedForeground)
                .frame(width: 24, height: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help("Pull request actions")
        .accessibilityLabel("Pull request actions")
        .fixedSize()
        .accessibilityIdentifier("pr-lifecycle-menu")
        .disabled(isWriting)
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func actionButton(
        _ action: GitHubPullRequestAction, on snapshot: GitHubPullRequestLifecycle,
        runs: [GitHubWorkflowApprovalRun] = []
    ) -> some View {
        Button(action.label) {
            confirmation = Confirmation(action: action, snapshot: snapshot, workflowRuns: runs)
        }
    }

    private func status(for snapshot: GitHubPullRequestLifecycle) -> String {
        let pr = snapshot.pullRequest
        if pr.state == "MERGED" { return String(localized: "Pull request merged") }
        if pr.state == "CLOSED" { return String(localized: "Pull request closed") }
        if pr.isDraft { return String(localized: "Draft pull request") }
        if pr.isInMergeQueue { return String(localized: "Pull request in merge queue") }
        if let autoMerge = pr.autoMergeRequest {
            return String(localized: "Auto-merge enabled · \(autoMerge.mergeMethod.label)")
        }
        if pr.hasConflicts { return String(localized: "This pull request has merge conflicts.") }
        if !allowsSinglePullRequestMerge { return String(localized: "Standalone merge actions are unavailable.") }
        if !snapshot.repository.canWrite {
            return String(localized: "Your GitHub CLI account lacks permission to merge.")
        }
        if pr.isMergeQueueEnabled { return String(localized: "This base branch uses a merge queue.") }
        if pr.canMergeNow { return String(localized: "Ready to merge") }
        if pr.mergeStateStatus == "BEHIND" { return String(localized: "The head branch is behind the base branch.") }
        if pr.mergeable == "UNKNOWN" { return String(localized: "GitHub is calculating mergeability.") }
        return String(localized: "Waiting for GitHub merge requirements.")
    }

    @ViewBuilder
    private func actionFeedback(_ result: Result<GitHubPullRequestActionResult, Error>) -> some View {
        switch result {
        case .success(.reverted(let reference)):
            Link("Open revert pull request #\(reference.number)", destination: reference.url)
        case .success(let result):
            Text(result.message).foregroundStyle(.secondary)
        case .failure(let error):
            Text(verbatim: error.localizedDescription).foregroundStyle(.red)
                .textSelection(.enabled)
                .accessibilityIdentifier("pr-lifecycle-error")
        }
    }

    @MainActor
    private func load() async {
        phase = .loading
        lifecycleChanged(nil)
        workflowRuns = nil
        do {
            let snapshot = try await reader.pullRequestLifecycle(for: details.reference)
            guard !Task.isCancelled else { return }
            phase = .ready(snapshot)
            lifecycleChanged(snapshot.matches(details) ? snapshot : nil)
            if snapshot.matches(details), snapshot.shouldCheckWorkflowRuns {
                do {
                    let runs = try await reader.pullRequestWorkflowRunsAwaitingApproval(on: snapshot)
                    if !Task.isCancelled { workflowRuns = .success(runs) }
                } catch {
                    if !Task.isCancelled { workflowRuns = .failure(error) }
                }
            }
        } catch {
            if !Task.isCancelled { phase = .failed(error.localizedDescription) }
        }
    }

    private func reloadDetails() {
        phase = .loading
        refresh()
    }

    @MainActor
    private func perform(_ item: Confirmation) {
        guard !isWriting, item.snapshot.reference == details.reference else { return }
        guard item.snapshot.matches(details) else {
            feedback = .failure(GitHubPullRequestActionError.changed)
            reloadDetails()
            return
        }
        isWriting = true
        feedback = nil
        Task {
            let result: Result<GitHubPullRequestActionResult, Error>
            do {
                let change = try await reader.performPullRequestAction(
                    item.action, on: item.snapshot, workflowRunIDs: item.workflowRuns.map(\.id)
                ) {
                    guard visibleReference == item.snapshot.reference else { throw GitHubPullRequestActionError.changed }
                    if item.action.requiresStandalonePullRequest, !standaloneMergeAllowed {
                        throw GitHubPullRequestActionError.unavailable
                    }
                }
                result = .success(change)
            } catch {
                result = .failure(error)
            }
            guard visibleReference == item.snapshot.reference else { return }
            isWriting = false
            feedback = result
            reloadDetails()
        }
    }
}

private extension GitHubPullRequestMergeMethod {
    var label: String {
        switch self {
        case .merge: String(localized: "Merge pull request")
        case .squash: String(localized: "Squash and merge")
        case .rebase: String(localized: "Rebase and merge")
        }
    }
}

private extension GitHubPullRequestAction {
    var compactLabel: String {
        switch self {
        case .merge: String(localized: "Merge")
        case .ready: String(localized: "Ready for review")
        default: label
        }
    }

    var label: String {
        switch self {
        case .merge(let method): method.label
        case .enqueue: String(localized: "Add to merge queue")
        case .dequeue: String(localized: "Remove from merge queue")
        case .enableAutoMerge(let method):
            switch method {
            case .merge: String(localized: "Enable auto-merge")
            case .squash: String(localized: "Enable auto-merge with squash")
            case .rebase: String(localized: "Enable auto-merge with rebase")
            }
        case .disableAutoMerge: String(localized: "Disable auto-merge")
        case .ready: String(localized: "Mark ready for review")
        case .draft: String(localized: "Convert to draft")
        case .updateBranch(.merge): String(localized: "Update branch by merging")
        case .updateBranch(.rebase): String(localized: "Update branch by rebasing")
        case .close: String(localized: "Close pull request")
        case .reopen: String(localized: "Reopen pull request")
        case .deleteBranch: String(localized: "Delete head branch")
        case .revert: String(localized: "Revert pull request")
        case .maintainerEdits(true): String(localized: "Allow maintainer edits")
        case .maintainerEdits(false): String(localized: "Disallow maintainer edits")
        case .approveWorkflows: String(localized: "Approve workflow runs")
        }
    }
}

private extension GitHubPullRequestActionResult {
    var message: String {
        switch self {
        case .saved: String(localized: "GitHub saved the pull request change.")
        case .merged: String(localized: "Pull request merged")
        case .mergeQueued: String(localized: "GitHub accepted the merge queue request.")
        case .mergeDequeued: String(localized: "GitHub removed the pull request from the merge queue.")
        case .autoMergeEnabled: String(localized: "GitHub enabled auto-merge.")
        case .branchUpdateRequested: String(localized: "GitHub accepted the branch update.")
        case .branchAlreadyCurrent: String(localized: "The branch is already up to date.")
        case .branchDeleted: String(localized: "GitHub deleted the head branch.")
        case .reverted: String(localized: "GitHub created the revert pull request.")
        case .workflowsApproved(let count): String(localized: "Approved \(count) workflow runs.")
        }
    }
}

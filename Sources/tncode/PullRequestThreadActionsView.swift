import SwiftUI

struct PullRequestThreadActionsView: View {
    @ObservedObject var model: WorkspaceModel
    let details: GitHubPullRequestDetails
    var currentThread: DraftProjectScope?
    var hasConflicts = false
    var findings: [String] = []
    var projectsChanged: ([PromptLinkProject]) -> Void = { _ in }
    var compact = false

    @Environment(\.openURL) private var openURL
    @State private var matches: (GitHubPullRequestReference, [PromptLinkProject])?
    @State private var checkout: PullRequestThreadCheckout?
    @State private var action: Task<Void, Never>?
    @State private var error: String?

    private struct Lookup: Equatable {
        var reference: GitHubPullRequestReference
        var revision: Int
        var projects: [ProjectPath]
    }

    private struct ProjectPath: Equatable {
        var id: UUID
        var path: String
    }

    private var lookup: Lookup {
        .init(reference: details.reference, revision: model.repositoryRevision,
              projects: model.projects.map { .init(id: $0.id, path: $0.path) })
    }

    private var projects: [PromptLinkProject] {
        guard let matches, matches.0 == details.reference else { return [] }
        return matches.1
    }

    private var busy: Bool { action != nil }

    private var targets: [PullRequestThreadTarget] {
        model.pullRequestThreadTargets(for: details.reference, in: projects)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Menu {
                threadActions
                    .disabled(busy || model.blocksLeavingThread)
                Divider()
                Button("Copy link") { copy(details.url.absoluteString) }
                Button("Copy PR number") { copy("#\(details.reference.number)") }
                if !details.headRef.isEmpty {
                    Button("Copy branch name") { copy(details.headRef) }
                }
                Button("Copy checkout command") { copy(details.checkoutCommand) }
                Button("Open on GitHub") { openURL(details.url) }
            } label: {
                HStack(spacing: 4) {
                    LucideIcon(.gitBranch, size: 14)
                    if !compact { Text("Check out").t3Font(size: 12, weight: .medium) }
                    LucideIcon(.chevronDown, size: 10)
                }
                .padding(.horizontal, 4)
                .frame(minHeight: 24)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Pull request thread actions")
            .accessibilityLabel("Pull request thread actions")
            .accessibilityIdentifier("pr-thread-actions")
            if let error, checkout == nil {
                Text(error)
                    .t3Font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
        .task(id: lookup) {
            matches = nil
            projectsChanged([])
            do {
                let projects = try await model.pullRequestProjects(for: details.reference)
                try Task.checkCancellation()
                matches = (details.reference, projects)
                projectsChanged(projects)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .sheet(item: $checkout, onDismiss: { error = nil }) { request in
            checkoutConfirmation(request)
        }
        .onChange(of: details.reference) { _, _ in cancel() }
        .onChange(of: details.headOID) { _, _ in cancel() }
        .onDisappear { cancel() }
    }

    @ViewBuilder
    private var threadActions: some View {
        let current = model.currentPullRequestThread(currentThread, for: details.reference)
        let canAttach = model.canAddPullRequestContext(to: currentThread)
        let linked = targets.filter(\.isLinked)
        let available = targets.filter { !$0.isLinked && $0.id != current?.id }
        let eligibleDrafts = targets.filter { target in
            projects.contains { $0.id == target.scope.projectID } && model.canCheckOutPullRequest(in: target)
        }
        let canStart = details.hasPinnedThreadHead && !projects.isEmpty

        if details.hasPinnedThreadHead, canAttach, let currentThread {
            Button("Add pull request to chat") {
                perform { try model.addPullRequestContext("", details: details, to: currentThread) }
            }
        }
        if canStart {
            Menu("Start thread") {
                ForEach(projects) { project in
                    Button(project.title) {
                        run { try await model.startPullRequestThread("", details: details, in: project, from: currentThread) }
                    }
                }
            }
            Menu("Check out in new thread") {
                ForEach(projects) { project in
                    Button(project.title) { prepare(in: project) }
                }
            }
            if !eligibleDrafts.isEmpty {
                Menu("Check out in existing draft") {
                    ForEach(eligibleDrafts) { target in
                        if let project = projects.first(where: { $0.id == target.scope.projectID }) {
                            Button(threadLabel(target)) { prepare(in: project, existing: target) }
                        }
                    }
                }
            }
        }
        if let current {
            Button(current.isLinked ? "Unlink from this thread" : "Link to this thread") {
                perform {
                    guard model.currentPullRequestThread(currentThread, for: details.reference)?.scope == current.scope else {
                        throw WorkspaceError("The selected thread or checkout changed. Reopen the pull request and try again.")
                    }
                    try model.setPullRequestThreadLink(details, linked: !current.isLinked, in: current)
                }
            }
        }
        if !available.isEmpty {
            Menu("Link to thread") {
                ForEach(available) { target in
                    Button(threadLabel(target)) {
                        perform { try model.setPullRequestThreadLink(details, linked: true, in: target) }
                    }
                }
            }
        }
        if !linked.isEmpty {
            Menu("Linked threads") {
                ForEach(linked) { target in
                    Menu(threadLabel(target)) {
                        Button("Open Thread") {
                            perform { try model.openPullRequestThread(target, for: details.reference) }
                        }
                        .disabled(!model.canOpenPullRequestThread(target))
                        Button("Unlink pull request") {
                            perform { try model.setPullRequestThreadLink(details, linked: false, in: target) }
                        }
                    }
                }
            }
        }
        if details.hasPinnedThreadHead, canAttach || canStart {
            let failing = details.checks.filter(\.hasFailureLog)
            if !failing.isEmpty {
                handoff("Fix checks", prompt: Self.checkPrompt(failing))
            }
            if !findings.isEmpty {
                handoff("Fix findings", prompt: Self.findingsPrompt(findings))
            }
            if hasConflicts, details.pullRequest.state == "OPEN" {
                handoff("Resolve conflicts", prompt: """
                Resolve the pull request’s merge conflicts against its base branch using the repository’s conventions.
                Verify the result locally and report the changes before publishing.
                """)
            }
        }
    }

    private func threadLabel(_ target: PullRequestThreadTarget) -> String {
        "\(target.title) · \(target.projectTitle)"
    }

    @ViewBuilder
    private func handoff(_ title: LocalizedStringKey, prompt: String) -> some View {
        let prompt = prompt + "\n\nVerify the review repository and head before making changes."
        if let currentThread, model.canAddPullRequestContext(to: currentThread) {
            Button(title) { perform { try model.addPullRequestContext(prompt, details: details, to: currentThread) } }
        } else {
            Menu(title) {
                ForEach(projects) { project in
                    Button(project.title) { prepare(in: project, prompt: prompt) }
                }
            }
        }
    }

    private static func checkPrompt(_ checks: [GitHubCheck]) -> String {
        let lines = checks.map { check in
            let title = [check.workflowName, check.name].compactMap { $0 }.joined(separator: " / ")
            return [title, check.status, check.url?.absoluteString].compactMap { $0 }.joined(separator: " · ")
        }
        return "Diagnose these failing pull request checks, fix the underlying failures, and verify the affected checks.\n\n"
            + quote(lines)
    }

    private static func findingsPrompt(_ findings: [String]) -> String {
        "Review these findings from the pull request. Verify and fix each actionable finding, then test the affected behavior.\n\n"
            + quote(findings)
    }

    private static func quote(_ lines: [String]) -> String {
        lines.joined(separator: "\n\n").components(separatedBy: .newlines).map { "> " + $0 }.joined(separator: "\n")
    }

    private func prepare(in project: PromptLinkProject, existing: PullRequestThreadTarget? = nil, prompt: String = "") {
        run {
            checkout = try await model.pullRequestThreadCheckout(
                details, in: project, existing: existing, prompt: prompt, from: currentThread
            )
        }
    }

    private func checkoutConfirmation(_ request: PullRequestThreadCheckout) -> some View {
        let target = request.target
        return VStack(alignment: .leading, spacing: 12) {
            Text("Check out pull request?").t3Font(.title3, weight: .semibold)
            Text(verbatim: target.details.url.absoluteString)
            Text(verbatim: "\(target.details.headRef) · \(target.details.headOID)")
                .t3Font(.caption, design: .monospaced)
            Text(verbatim: target.root)
            if let draft = request.draft {
                Text("Use a new worktree for the draft “\(draft.title)”.")
            } else {
                Text("Check out this commit in a new worktree for \(target.project.title).")
            }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { checkout = nil }
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Button(busy ? "Checking out…" : "Check out") {
                    run {
                        try await model.checkOutPullRequestThread(request)
                        checkout = nil
                    }
                }
                .disabled(busy || model.operationsInProgress)
            }
        }
        .textSelection(.enabled)
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(busy)
    }

    private func copy(_ text: String) {
        perform {
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(text, forType: .string) else {
                throw WorkspaceError("Couldn’t copy to the clipboard.")
            }
        }
    }

    private func perform(_ operation: () throws -> Void) {
        error = nil
        do { try operation() }
        catch { self.error = error.localizedDescription }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        error = nil
        action = Task {
            defer { action = nil }
            do { try await operation() }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func cancel() {
        action?.cancel()
        checkout = nil
    }
}

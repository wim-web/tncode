import SwiftUI

struct PullRequestThreadActionsView<Content: View>: View {
    var actions: PullRequestThreadActions
    @ViewBuilder let content: (PullRequestThreadActions) -> Content

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestThreadActionsView.body")
        actions.present(in: content(actions))
    }
}

@MainActor
struct PullRequestThreadActions: DynamicProperty {
    @ObservedObject var model: WorkspaceModel
    let details: GitHubPullRequestDetails
    var currentThread: DraftProjectScope?
    var hasConflicts = false
    var findings: [String] = []
    var projectsChanged: ([PromptLinkProject]) -> Void = { _ in }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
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

    private var canStart: Bool { details.hasPinnedThreadHead && !projects.isEmpty }

    private var targets: [PullRequestThreadTarget] {
        model.pullRequestThreadTargets(for: details.reference, in: projects)
    }

    func checkoutMenu(compact: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestThreadActions.checkoutMenu")
        return Menu {
            DeferredMenuContent { checkoutItems(in: targets) }
        } label: {
            HStack(spacing: 4) {
                LucideIcon(.gitBranch, size: 14)
                if !compact { Text("Check out") }
                LucideIcon(.chevronDown, size: 14)
                    .foregroundStyle(T3Palette(colorScheme, themes).mutedForeground)
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(T3SmallButtonStyle(kind: .outline, height: 24))
        .fixedSize()
        .disabled(!canStart || busy || model.blocksLeavingThread)
        .help("Check out")
        .accessibilityLabel("Check out")
        .accessibilityIdentifier("pr-thread-actions")
    }

    func overflowItems(includesCheckout: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestThreadActions.overflowItems")
        return DeferredMenuContent {
            threadActions(includesCheckout: includesCheckout)
                .disabled(busy || model.blocksLeavingThread)
        }
    }

    fileprivate func present<Content: View>(in content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestThreadActions.present")
        return VStack(alignment: .leading, spacing: 6) {
            content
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
    private func threadActions(includesCheckout: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestThreadActions.threadActions")
        let current = model.currentPullRequestThread(currentThread, for: details.reference)
        let canAttach = model.canAddPullRequestContext(to: currentThread)
        let targets = self.targets
        let linked = targets.filter(\.isLinked)
        let available = targets.filter { !$0.isLinked && $0.id != current?.id }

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
            if includesCheckout { checkoutItems(in: targets) }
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
                handoff("Resolve conflicts", prompt: PullRequestThreadHandoff.conflicts)
            }
        }
    }

    @ViewBuilder
    private func checkoutItems(in targets: [PullRequestThreadTarget]) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestThreadActions.checkoutItems")
        let eligibleDrafts = targets.filter { target in
            projects.contains { $0.id == target.scope.projectID } && model.canCheckOutPullRequest(in: target)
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

    private func threadLabel(_ target: PullRequestThreadTarget) -> String {
        "\(target.title) · \(target.projectTitle)"
    }

    @ViewBuilder
    private func handoff(_ title: LocalizedStringKey, prompt: String) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestThreadActions.handoff")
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
        let _ = DiagnosticActivity.shared.count("PullRequestThreadActions.checkoutConfirmation")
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

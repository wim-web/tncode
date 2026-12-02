import Foundation

enum PullRequestWorktreePreparation {
    case changed(PullRequestPromptLinkTarget.Checkout)
    case ready(GitWorkspace.PendingCheckout, PullRequestPromptLinkTarget.Checkout)

    var changedTarget: PullRequestPromptLinkTarget.Checkout? {
        guard case let .changed(target) = self else { return nil }
        return target
    }
}

struct PullRequestThreadTarget: Identifiable {
    let scope: ThreadGitHubScope
    let title: String
    let projectTitle: String
    let isLinked: Bool

    var id: UUID { scope.threadID }

    init(project: Project, thread: Conversation, reference: GitHubPullRequestReference) {
        scope = ThreadGitHubScope(project: project, thread: thread)
        title = thread.displayTitle
        projectTitle = project.displayTitle
        isLinked = thread.pullRequestLinks.contains { $0.reference == reference }
    }
}

struct PullRequestThreadCheckout: Identifiable {
    let id = UUID()
    let target: PullRequestPromptLinkTarget.Checkout
    let draft: PullRequestThreadTarget?
    let threadRevision: Int
    let prompt: String
}

extension GitHubPullRequestDetails {
    var hasPinnedThreadHead: Bool { headOID.wholeMatch(of: #/[0-9a-f]{40}/#) != nil }

    var checkoutCommand: String {
        "gh pr checkout \(reference.number) --repo \(reference.repository.cliName)"
    }

    func threadPrompt(_ text: String) -> String {
        let context = """
        Pull request: \(reference.url.absoluteString)
        Repository: \(reference.repository.slug)
        Reviewed head commit: \(headOID)
        Head branch: \(Self.threadContextField(headRef))
        Base branch: \(Self.threadContextField(baseRef))
        Title: \(Self.threadContextField(pullRequest.title))
        """
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return context }
        return context + "\n\n" + text
    }

    private static func threadContextField(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}

extension WorkspaceModel {
    func pullRequestProjects(for reference: GitHubPullRequestReference) async throws -> [PromptLinkProject] {
        let url = URLComponents(string: "\(ThreadLink.scheme)://new/v1?pr=\(reference.url.absoluteString)")
        guard let url = url?.url else { throw WorkspaceError("This prompt link is invalid.") }
        let review = PromptLinkReview(link: try PromptLink(url: url), alreadyOpened: false)
        return try await matchingGitHubProjects(for: review) { try Task.checkCancellation() }
    }

    func pullRequestThreadTargets(
        for reference: GitHubPullRequestReference,
        in matchingProjects: [PromptLinkProject]
    ) -> [PullRequestThreadTarget] {
        threadProjects.flatMap { project in
            let matches = matchingProjects.contains { $0.matches(project) }
            return project.conversations.compactMap { thread -> PullRequestThreadTarget? in
                guard !thread.archived else { return nil }
                let target = PullRequestThreadTarget(project: project, thread: thread, reference: reference)
                return matches || target.isLinked ? target : nil
            }
        }
    }

    func currentPullRequestThread(_ scope: DraftProjectScope?, for reference: GitHubPullRequestReference)
        -> PullRequestThreadTarget? {
        guard let scope, scope == draftProjectScope, let project, let conversation, !conversation.archived else {
            return nil
        }
        return PullRequestThreadTarget(project: project, thread: conversation, reference: reference)
    }

    func addPullRequestContext(_ text: String, details: GitHubPullRequestDetails, to scope: DraftProjectScope) throws {
        try requirePullRequestHead(details)
        let context = details.threadPrompt(text)
        let updated = draft.isEmpty || draft == context ? context : draft + "\n\n" + context
        try applyPullRequestComposerText(updated, to: scope)
    }

    func startPullRequestThread(
        _ text: String, details: GitHubPullRequestDetails, preferring projectID: UUID? = nil,
        from scope: DraftProjectScope? = nil
    ) async throws {
        try requirePullRequestThreadNavigation()
        try requirePullRequestHead(details)
        let revision = threadSelectionRevision
        guard scope == nil || scope == draftProjectScope else { throw Self.pullRequestThreadChanged }
        let matches = try await pullRequestProjects(for: details.reference)
        try requirePullRequestThreadNavigation()
        guard revision == threadSelectionRevision else { throw Self.pullRequestThreadChanged }
        guard let project = matches.first(where: { $0.id == projectID }) ?? matches.first else {
            throw WorkspaceError("No registered project matches this pull request’s repository.")
        }
        try await startPullRequestThread(text, details: details, in: project, from: scope)
    }

    func startPullRequestThread(
        _ text: String, details: GitHubPullRequestDetails, in project: PromptLinkProject,
        from scope: DraftProjectScope?
    ) async throws {
        try requirePullRequestThreadNavigation()
        try requirePullRequestHead(details)
        let revision = threadSelectionRevision
        guard scope == nil || scope == draftProjectScope else { throw Self.pullRequestThreadChanged }
        _ = try pullRequestProjectIndex(project)
        try await validatePullRequestRepository(details.reference.repository, in: project)
        try requirePullRequestThreadNavigation()
        guard revision == threadSelectionRevision else { throw Self.pullRequestThreadChanged }
        try createPullRequestDraft(text, details: details, in: project)
    }

    private func createPullRequestDraft(
        _ text: String, details: GitHubPullRequestDetails, in project: PromptLinkProject
    ) throws {
        let index = try pullRequestProjectIndex(project)
        var updated = workspace
        var draft = updated.newThreadWorkspace(for: updated.projects[index]).newDraft()
        draft.composerText = details.threadPrompt(text)
        draft.setPullRequestLink(details, linked: true)
        updated.projects[index].selectDraft(seed: draft)
        updated.selectedProject = project.id
        try savePullRequestThreadState(updated, selectingThread: true)
    }

    func setPullRequestThreadLink(
        _ details: GitHubPullRequestDetails, linked: Bool, in target: PullRequestThreadTarget
    ) throws {
        try requirePullRequestThreadNavigation()
        let (project, thread) = try pullRequestThreadIndices(target)
        var updated = workspace
        updated.projects[project].conversations[thread].setPullRequestLink(details, linked: linked)
        try savePullRequestThreadState(updated, selectingThread: false)
    }

    func openPullRequestThread(_ target: PullRequestThreadTarget, for reference: GitHubPullRequestReference) throws {
        try requirePullRequestThreadNavigation()
        let (project, thread) = try pullRequestThreadIndices(target)
        var updated = workspace
        let destination = updated.projects[project].conversations[thread]
        guard canOpenPullRequestThread(target),
              destination.pullRequestLinks.contains(where: { $0.reference == reference }) else {
            throw WorkspaceError("The linked thread’s checkout is unavailable.")
        }
        updated.projects[project].selectedConversation = destination.id
        updated.selectedProject = updated.projects[project].id
        try savePullRequestThreadState(updated, selectingThread: true)
    }

    func canOpenPullRequestThread(_ target: PullRequestThreadTarget) -> Bool {
        let directory = target.scope.directory
        guard directory.hasPrefix("/"), !directory.utf8.contains(0) else { return false }
        return (try? ProjectFolder.existing(at: URL(fileURLWithPath: directory, isDirectory: true))) != nil
    }

    func canCheckOutPullRequest(in target: PullRequestThreadTarget) -> Bool {
        guard let (project, thread) = try? pullRequestThreadIndices(target) else { return false }
        let destination = workspace.projects[project].conversations[thread]
        return destination.canDiscardDraft && destination.importedPiSessionID == nil &&
            (destination.workingLocation == .project || destination.workingLocation.needsWorktree) &&
            pullRequestDraftHasNoHistory(target.scope)
    }

    func pullRequestThreadCheckout(
        _ details: GitHubPullRequestDetails, in project: PromptLinkProject,
        existing draft: PullRequestThreadTarget? = nil, prompt: String = "", from scope: DraftProjectScope? = nil
    ) async throws -> PullRequestThreadCheckout {
        try requirePullRequestThreadNavigation()
        try requirePullRequestHead(details)
        let revision = threadSelectionRevision
        guard scope == nil || scope == draftProjectScope else { throw Self.pullRequestThreadChanged }
        _ = try pullRequestProjectIndex(project)
        let root = try await GitWorkspace(path: project.path).repositoryRoot()
        try await validatePullRequestRepository(details.reference.repository, in: project)
        try requirePullRequestThreadNavigation()
        let checkout = PullRequestThreadCheckout(target: .init(project: project, root: root, details: details),
                                                 draft: draft, threadRevision: revision, prompt: prompt)
        try validatePullRequestThreadCheckout(checkout)
        return checkout
    }

    func checkOutPullRequestThread(_ checkout: PullRequestThreadCheckout) async throws {
        try requirePullRequestThreadNavigation()
        try validatePullRequestThreadCheckout(checkout)
        try await performGitMutation {
            let result = try await preparePullRequestWorktree(checkout.target) {
                try validatePullRequestThreadCheckout(checkout)
            }
            guard case let .ready(worktree, current) = result else {
                throw WorkspaceError("The pull request head changed. Refresh the pull request and confirm the new commit.")
            }
            let index = try pullRequestProjectIndex(current.project)
            var updated = workspace
            let location = ThreadLocation.worktree(path: worktree.path, base: worktree.head)
            let prompt = checkout.prompt
            if let target = checkout.draft {
                let (_, thread) = try pullRequestThreadIndices(target)
                var draft = updated.projects[index].conversations[thread]
                draft.location = location
                draft.worktreeStartsFromRemote = nil
                if !prompt.isEmpty {
                    draft.composerText = [draft.composerText, current.details.threadPrompt(prompt)]
                        .compactMap { $0 }.joined(separator: "\n\n")
                }
                draft.setPullRequestLink(current.details, linked: true)
                updated.projects[index].conversations[thread] = draft
                updated.projects[index].selectedConversation = draft.id
            } else {
                var draft = Conversation(id: worktree.owner, title: "New thread", location: location, isDraft: true)
                if !prompt.isEmpty { draft.composerText = current.details.threadPrompt(prompt) }
                draft.setPullRequestLink(current.details, linked: true)
                updated.projects[index].selectDraft(seed: draft)
            }
            clearPendingPullRequestCheckout(worktree, in: &updated.projects[index])
            updated.selectedProject = current.project.id
            try savePullRequestThreadState(updated, selectingThread: true)
        }
    }

    private func validatePullRequestThreadCheckout(_ checkout: PullRequestThreadCheckout) throws {
        try Task.checkCancellation()
        guard checkout.threadRevision == threadSelectionRevision else { throw Self.pullRequestThreadChanged }
        let project = checkout.target.project
        _ = try pullRequestProjectIndex(project)
        if let draft = checkout.draft {
            guard draft.scope.projectID == project.id, canCheckOutPullRequest(in: draft) else {
                throw Self.pullRequestThreadChanged
            }
        }
    }

    private func pullRequestThreadIndices(_ target: PullRequestThreadTarget) throws -> (project: Int, thread: Int) {
        let scope = target.scope
        guard let p = workspace.projects.firstIndex(where: { $0.id == scope.projectID && $0.detached != true }),
              let t = workspace.projects[p].conversations.firstIndex(where: { $0.id == scope.threadID && !$0.archived }),
              ThreadGitHubScope(project: workspace.projects[p], thread: workspace.projects[p].conversations[t]) == scope else {
            throw Self.pullRequestThreadChanged
        }
        return (p, t)
    }

    private func requirePullRequestHead(_ details: GitHubPullRequestDetails) throws {
        guard details.hasPinnedThreadHead else {
            throw WorkspaceError("GitHub didn’t provide a valid head for this checkout.")
        }
    }

    private static var pullRequestThreadChanged: WorkspaceError {
        WorkspaceError("The selected thread or checkout changed. Reopen the pull request and try again.")
    }
}

private extension Conversation {
    mutating func setPullRequestLink(_ details: GitHubPullRequestDetails, linked: Bool) {
        let match = pullRequestLinks.contains { $0.reference == details.reference }
        guard match != linked else { return }
        if linked {
            linkedPullRequests = pullRequestLinks + [.init(reference: details.reference, title: details.pullRequest.title)]
        } else {
            let remaining = pullRequestLinks.filter { $0.reference != details.reference }
            linkedPullRequests = remaining.isEmpty ? nil : remaining
            stopPullRequestWatch(details.reference)
        }
    }
}

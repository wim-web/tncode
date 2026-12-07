import Foundation
import SwiftUI

/// The folder a thread's Git actions run in, and the thread that asked.
struct GitActionsContext: Hashable {
    let projectID: UUID
    let threadID: UUID
    let directory: String
    /// The project's name, for "Git actions for {name}" and the commit dialog's Folder.
    let name: String
}

/// One running action's row: its phase, when the phase started and Git's last line. It changes often, so only
/// the running row observes it.
@MainActor
final class GitActionRun: ObservableObject {
    @Published private(set) var progress: GitActionProgress

    init(_ progress: GitActionProgress) { self.progress = progress }

    func phase(_ label: String) {
        progress.label = label
        progress.phaseStartedAt = Date()
        progress.lastOutputLine = nil
        countChanges(as: "GitActionRun change")
    }

    func output(_ text: String) {
        if let line = GitActionProgress.lastLine(of: text) { progress.lastOutputLine = line }
    }
}

struct GitCommitDialogRequest: Identifiable, Equatable {
    let id = UUID()
    let context: GitActionsContext
    /// The message of the last commit from the dialog that failed, offered again.
    var draft = ""
}

struct GitPublishRequest: Identifiable, Equatable {
    let id = UUID()
    let context: GitActionsContext
}

struct GitConfirmationRequest: Identifiable {
    let id = UUID()
    let context: GitActionsContext
    let confirmation: GitDefaultBranchConfirmation
}

/// Thread details' Git actions for every folder: the status each one last read, the action running in it, the
/// ten-second success row, and the commit and default-branch dialogs. It outlives the card, so an action keeps
/// going (and keeps showing) when the card shrinks or the thread changes.
@MainActor
final class GitActionsStore: ObservableObject {
    init() {
        countChanges(as: "GitActionsStore change")
    }

    struct Read: Equatable {
        var status: GitActionsStatus?
        var error: String?
    }

    @Published private(set) var reads: [String: Read] = [:]
    @Published private(set) var runs: [String: GitActionRun] = [:]
    @Published private(set) var successes: [String: GitActionSuccess] = [:]
    @Published private(set) var initializing: Set<String> = []
    @Published var commitDialog: GitCommitDialogRequest?
    @Published var confirmation: GitConfirmationRequest?
    @Published var publishDialog: GitPublishRequest?
    @Published private(set) var publishing: Set<String> = []
    /// The message a failed commit from the dialog had, offered again the next time it opens.
    private(set) var commitDrafts: [String: String] = [:]
    private var refreshing: [String: Task<Void, Never>] = [:]
    private var refreshAgain: Set<String> = []
    private var expiries: [String: Task<Void, Never>] = [:]

    func isBusy(_ directory: String) -> Bool {
        runs[directory] != nil || initializing.contains(directory) || publishing.contains(directory)
    }

    /// Reads the folder's status again. A read already under way is followed by one more, so nothing that changed
    /// meanwhile is missed, and reads never pile up.
    func refresh(_ directory: String) {
        guard refreshing[directory] == nil else {
            refreshAgain.insert(directory)
            return
        }
        refreshing[directory] = Task { [weak self] in
            let read: Read
            do {
                read = Read(status: try await GitWorkspace(path: directory).actionsStatus(), error: nil)
            } catch {
                read = Read(status: self?.reads[directory]?.status, error: error.localizedDescription)
            }
            guard let self else { return }
            if reads[directory] != read { reads[directory] = read }
            refreshing[directory] = nil
            if refreshAgain.remove(directory) != nil { refresh(directory) }
        }
    }

    func openCommitDialog(_ context: GitActionsContext) {
        refresh(context.directory)
        commitDialog = GitCommitDialogRequest(context: context,
                                              draft: commitDrafts.removeValue(forKey: context.directory) ?? "")
    }

    // MARK: Actions

    /// `runGitActionWithPrompt`: runs a stacked action, or first asks before it pushes to the default branch.
    /// Returns false when the action did not start.
    @discardableResult
    func run(_ action: GitStackedAction, context: GitActionsContext, model: WorkspaceModel,
             commitMessage: String? = nil, filePaths: [String]? = nil, featureBranch: Bool = false,
             skipDefaultBranchPrompt: Bool = false) -> Bool {
        let directory = context.directory
        guard !isBusy(directory), let status = reads[directory]?.status, status.isRepo else { return false }
        let includesCommit = action.commits && (action == .commit || status.hasWorkingTreeChanges || featureBranch)
        if !skipDefaultBranchPrompt,
           action.needsDefaultBranchConfirmation(onDefaultBranch: !featureBranch && status.isDefaultRef),
           let branch = status.refName {
            confirmation = GitConfirmationRequest(context: context, confirmation: GitDefaultBranchConfirmation(
                action: action, branch: branch, includesCommit: includesCommit,
                hasWorkingTreeChanges: status.hasWorkingTreeChanges, commitMessage: commitMessage, filePaths: filePaths))
            return false
        }
        clear(directory)
        let run = GitActionRun(GitActionProgress(operation: .action,
                                                 label: String(localized: "Starting source control action..."),
                                                 phaseStartedAt: Date()))
        runs[directory] = run
        let writing = model.commitWritingSettings
        let inherited = model.effectiveModel
        Task { [weak self] in
            do {
                let success = try await Self.perform(action, context: context, model: model, status: status,
                                                     commitMessage: commitMessage, filePaths: filePaths,
                                                     featureBranch: featureBranch, run: run, writing: writing,
                                                     inherited: inherited)
                self?.succeed(directory, success)
            } catch is CancellationError {
            } catch {
                self?.fail(context, model: model, title: String(localized: "Action failed"), error: error)
                if action == .commit, let commitMessage, !commitMessage.isEmpty, self?.commitDrafts[directory] == nil {
                    self?.commitDrafts[directory] = commitMessage
                }
            }
            self?.finish(directory)
        }
        return true
    }

    /// The quick action's Pull: `git pull --ff-only`.
    func pull(context: GitActionsContext, model: WorkspaceModel) {
        let directory = context.directory
        guard !isBusy(directory) else { return }
        clear(directory)
        runs[directory] = GitActionRun(GitActionProgress(operation: .pull,
                                                         label: String(localized: "Pulling latest changes..."),
                                                         phaseStartedAt: Date()))
        Task { [weak self] in
            do {
                let result = try await model.performGitMutation {
                    try await GitWorkspace(path: directory).pullFastForward()
                }
                let success: GitActionSuccess
                if result.pulled {
                    let description = result.upstream.map { String(localized: "Updated \(result.refName) from \($0)") }
                        ?? String(localized: "Updated \(result.refName) from upstream")
                    success = GitActionSuccess(title: String(localized: "Pulled"), description: description,
                                               expiresAt: Date().addingTimeInterval(GitActionSuccess.duration))
                } else {
                    success = GitActionSuccess(title: String(localized: "Already up to date"),
                                               description: String(localized: "\(result.refName) is already synchronized."),
                                               expiresAt: Date().addingTimeInterval(GitActionSuccess.duration))
                }
                self?.succeed(directory, success)
            } catch is CancellationError {
            } catch {
                self?.fail(context, model: model, title: String(localized: "Pull failed"), error: error)
            }
            self?.finish(directory)
        }
    }

    /// "Publish repository": a new GitHub repository, added as a remote, with the branch pushed to it.
    func publish(_ context: GitActionsContext, owner: String, name: String, isPrivate: Bool, remoteName: String,
                 using transport: GitPublishProtocol, model: WorkspaceModel) async throws -> GitPublishResult {
        let directory = context.directory
        guard !isBusy(directory) else { throw WorkspaceError("Git action in progress.") }
        publishing.insert(directory)
        defer {
            publishing.remove(directory)
            refresh(directory)
        }
        let reader = model.gitHubReader(directory: directory)
        let viewer = try await reader.viewerLogin()
        let repository = try await reader.createRepository(owner: owner, name: name, isPrivate: isPrivate, viewer: viewer)
        return try await model.performGitMutation {
            try await GitWorkspace(path: directory).publish(to: repository, remoteName: remoteName, using: transport)
        }
    }

    /// "Initialize Git" in a folder that is not a repository yet.
    func initialize(context: GitActionsContext, model: WorkspaceModel) {
        let directory = context.directory
        guard !isBusy(directory) else { return }
        initializing.insert(directory)
        Task { [weak self] in
            do {
                try await model.performGitMutation { try await GitWorkspace(path: directory).initRepository() }
            } catch {
                self?.fail(context, model: model, title: String(localized: "Git initialization failed"), error: error)
            }
            self?.initializing.remove(directory)
            self?.refresh(directory)
        }
    }

    private func clear(_ directory: String) {
        successes[directory] = nil
        expiries.removeValue(forKey: directory)?.cancel()
    }

    private func finish(_ directory: String) {
        runs[directory] = nil
        refresh(directory)
    }

    private func succeed(_ directory: String, _ success: GitActionSuccess) {
        successes[directory] = success
        expiries[directory]?.cancel()
        expiries[directory] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(GitActionSuccess.duration))
            guard !Task.isCancelled, let self, successes[directory] == success else { return }
            successes[directory] = nil
            expiries[directory] = nil
        }
    }

    /// T3 Code's failure toast: it stays until it is closed, and only shows while the thread that ran the action
    /// is open.
    private func fail(_ context: GitActionsContext, model: WorkspaceModel, title: String, error: Error) {
        model.toasts.error(title, error, timeout: 0, threadID: context.threadID)
    }

    // MARK: The stacked action

    /// `runStackedAction`: an optional feature branch, the commit (with a generated message when none was
    /// given), the push and the pull request, each as its own phase of the running row.
    private static func perform(_ action: GitStackedAction, context: GitActionsContext, model: WorkspaceModel,
                                status: GitActionsStatus, commitMessage: String?, filePaths: [String]?,
                                featureBranch: Bool, run: GitActionRun, writing: CommitWritingSettings,
                                inherited: ModelSettings) async throws -> GitActionSuccess {
        let git = GitWorkspace(path: context.directory)
        let output: @Sendable (String) -> Void = { [weak run] text in
            Task { @MainActor in run?.output(text) }
        }
        let wantsPush = action == .push || action == .commitPush || action == .commitPushPullRequest
            || (action == .createPullRequest && (!status.hasUpstream || status.aheadCount > 0))
        if featureBranch && !action.commits {
            throw WorkspaceError("Feature-branch checkout is only supported for commit actions.")
        }
        if !featureBranch && (wantsPush || action.opensPullRequest) && status.refName == nil {
            throw WorkspaceError("Cannot push from detached HEAD.")
        }
        // `ensurePrHeadIsNotBase`: a pull request from the branch it would target fails before anything is committed
        // or pushed.
        if action.opensPullRequest, !featureBranch, let branch = status.refName {
            let reader = model.gitHubReader(directory: context.directory)
            let service = GitHubAgentPullRequests(reader: reader, repository: try await reader.repository())
            _ = try await service.pullRequestBase(branch: branch, git: git)
        }

        var committed: (sha: String, subject: String)?
        if action.commits {
            let root = try await git.repositoryRoot()
            let current = Set(try await git.changes(in: root).map(\.path))
            let paths = filePaths.map(Set.init) ?? current
            if !paths.isEmpty {
                var message: String
                var reviewed: GitWorkspace.CommitContext?
                if let custom = commitMessage.flatMap(GitCommitMessage.init) {
                    message = custom.text
                } else {
                    run.phase(String(localized: "Generating commit message..."))
                    let checkout = GitCheckoutRevision(root: root, branch: try await git.currentBranch(),
                                                       head: try await git.headObjectID())
                    let reviewedContext = try await git.commitContext(paths: paths, checkout: checkout,
                                                                      includeRelatedSubjects: writing.style == .repository)
                    message = try await model.generateCommitMessage(reviewedContext, writing: writing,
                                                                    inheritedModel: inherited)
                    reviewed = reviewedContext
                }
                let subject = GitCommitMessage(message)?.subject ?? message
                if featureBranch {
                    run.phase(String(localized: "Preparing feature branch..."))
                    _ = try await model.performGitMutation { try await git.checkOutFeatureBranch(named: subject) }
                    // The reviewed tree was read on the previous branch; commit the selection as it is now.
                    reviewed = nil
                }
                run.phase(String(localized: "Committing..."))
                let finalMessage = message
                let finalReviewed = reviewed
                try await model.performGitMutation {
                    try await git.commit(message: finalMessage, paths: paths, generatedFrom: finalReviewed, onOutput: output)
                }
                committed = (try await git.headObjectID() ?? "", subject)
            }
        }

        var pushed: GitPushResult?
        if wantsPush {
            run.phase(String(localized: "Pushing..."))
            pushed = try await model.performGitMutation { try await git.pushCurrentBranch(onOutput: output) }
        }

        let expires = Date().addingTimeInterval(GitActionSuccess.duration)
        if action.opensPullRequest {
            run.phase(String(localized: "Preparing PR..."))
            let (details, created) = try await openPullRequest(context: context, model: model, run: run,
                                                               writing: writing, inherited: inherited)
            try? model.linkGitActionsPullRequest(details, created: created, projectID: context.projectID,
                                                 threadID: context.threadID)
            if created { return GitActionSuccess(title: String(localized: "Created PR"), expiresAt: expires) }
            return GitActionSuccess(title: String(localized: "Opened PR #\(details.reference.number)"),
                                    description: details.pullRequest.title, expiresAt: expires)
        }
        if let pushed {
            let title = committed.map { String(localized: "Pushed \(String($0.sha.prefix(7))) to \(pushed.upstream)") }
                ?? String(localized: "Pushed to \(pushed.upstream)")
            return GitActionSuccess(title: title, description: committed?.subject, expiresAt: expires)
        }
        if let committed {
            return GitActionSuccess(title: String(localized: "Committed \(String(committed.sha.prefix(7)))"),
                                    description: committed.subject, expiresAt: expires)
        }
        return GitActionSuccess(title: String(localized: "Done"), expiresAt: expires)
    }

    /// `runPrStep`: the branch's open pull request, or a new one whose title and body the commit writing model
    /// drafts from the branch's commits and diff. It goes through the same creation path as `pull_request_create`.
    private static func openPullRequest(context: GitActionsContext, model: WorkspaceModel, run: GitActionRun,
                                        writing: CommitWritingSettings, inherited: ModelSettings)
        async throws -> (GitHubPullRequestDetails, created: Bool) {
        let reader = model.gitHubReader(directory: context.directory)
        let repository = try await reader.repository()
        let service = GitHubAgentPullRequests(reader: reader, repository: repository)
        let target = try await service.createTarget(base: nil)
        if let existing = try await service.branchPullRequest(target.branch) {
            return (try await reader.linkedPullRequestDetails(for: existing), false)
        }
        run.phase(String(localized: "Generating PR content..."))
        let git = GitWorkspace(path: context.directory)
        // `resolveBaseRangeRef`: a recorded ref as it is, a branch name at its remote's copy when there is one.
        let base = target.baseRef.hasPrefix("refs/") ? target.baseRef
            : try await git.pullRequestBaseRef(target.baseRef) ?? target.baseRef
        let range = try await git.rangeContext(base: base)
        let content = try await model.generatePullRequestContent(base: target.base, head: target.branch, range: range,
                                                                 directory: context.directory, writing: writing,
                                                                 inheritedModel: inherited)
        run.phase(String(localized: "Preparing PR..."))
        return try await service.create(title: content.title, body: content.body, draft: false, target: target,
                                        beforeWrite: {})
    }
}

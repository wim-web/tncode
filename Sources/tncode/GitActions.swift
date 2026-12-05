import Foundation

// T3 Code's Git actions in Thread details (GitActionsControl): the decision table for the primary button, the
// chevron menu and its disabled reasons, the default-branch confirmation and the feature-branch name. Everything
// here is a pure function of a `GitActionsStatus`, so the card and the tests share it.

/// What the Git actions read about a thread's folder (T3 Code's VCS status): the ref, the working tree with its
/// per-file line counts, the upstream and remotes, how far the branch is ahead of or behind them, and whether
/// the branch already has an open pull request.
struct GitActionsStatus: Equatable, Sendable {
    struct File: Hashable, Sendable {
        let path: String
        let insertions: Int
        let deletions: Int
    }

    var isRepo = true
    /// The repository's top-level folder, for opening a file from the commit dialog.
    var rootPath: String?
    /// The checked-out branch; nil on a detached HEAD.
    var refName: String?
    var isDefaultRef = false
    var hasWorkingTreeChanges = false
    var files: [File] = []
    var insertions = 0
    var deletions = 0
    var hasUpstream = false
    /// Any remote at all, as T3 Code's `hasPrimaryRemote`.
    var hasPrimaryRemote = false
    var aheadCount = 0
    var behindCount = 0
    var aheadOfDefaultCount = 0
    /// `pr.state === "open"`: the branch has an open pull request.
    var hasOpenPullRequest = false

    static let notRepository = GitActionsStatus(isRepo: false)
}

/// The stacked actions T3 Code's server runs in one go (`runStackedAction`).
enum GitStackedAction: String, Equatable, Sendable {
    case commit
    case push
    case createPullRequest = "create_pr"
    case commitPush = "commit_push"
    case commitPushPullRequest = "commit_push_pr"

    var commits: Bool { [.commit, .commitPush, .commitPushPullRequest].contains(self) }
    var opensPullRequest: Bool { self == .createPullRequest || self == .commitPushPullRequest }

    /// vcs.ts `requiresDefaultRefConfirmation`: pushing to the default branch asks first; a plain commit does not.
    func needsDefaultBranchConfirmation(onDefaultBranch: Bool) -> Bool {
        onDefaultBranch && self != .commit
    }
}

/// The primary button of the split control (`resolveQuickAction`).
struct GitQuickAction: Equatable {
    enum Kind: Equatable {
        case run(GitStackedAction)
        case pull
        case publish
        case hint
    }

    let label: String
    let kind: Kind
    let disabled: Bool
    var hint: String?

    enum Icon: Equatable { case commit, push, pull, publish, pullRequest, info }

    /// GitActionsControl's quick action icon: commit, cloud upload for pushes and publishing, cloud download for
    /// pull, the provider's mark for pull requests, and an info glyph for the other hints.
    var icon: Icon {
        switch kind {
        case .publish: return .publish
        case .pull: return .pull
        case .run(.commit): return .commit
        case .run(.push), .run(.commitPush): return .push
        case .run: return .pullRequest
        case .hint:
            if label == Self.commitLabel { return .commit }
            if label == Self.pushLabel { return .push }
            return .info
        }
    }

    static var commitLabel: String { String(localized: "Commit") }
    static var pushLabel: String { String(localized: "Push") }

    private static func hint(_ label: String, _ hint: String) -> Self {
        GitQuickAction(label: label, kind: .hint, disabled: true, hint: hint)
    }

    private static func run(_ label: String, _ action: GitStackedAction) -> Self {
        GitQuickAction(label: label, kind: .run(action), disabled: false)
    }

    /// T3 Code's quick action: what one click should do next for this branch.
    static func resolve(_ status: GitActionsStatus?, busy: Bool) -> Self {
        if busy { return hint(commitLabel, String(localized: "Git action in progress.")) }
        guard let status else { return hint(commitLabel, String(localized: "Git status is unavailable.")) }
        guard status.refName != nil else {
            return hint(commitLabel, String(localized: "Create and checkout a ref before pushing or opening a pull request."))
        }
        let openPullRequest = status.hasOpenPullRequest
        let ahead = status.aheadCount > 0
        let aheadOfDefault = status.aheadOfDefaultCount > 0
        let behind = status.behindCount > 0
        let onDefault = status.isDefaultRef
        if status.hasWorkingTreeChanges {
            if behind || (!status.hasUpstream && !status.hasPrimaryRemote) { return run(commitLabel, .commit) }
            if openPullRequest || onDefault { return run(String(localized: "Commit & push"), .commitPush) }
            return run(String(localized: "Commit, push & PR"), .commitPushPullRequest)
        }
        let upToDate = hint(commitLabel, String(localized: "Branch is up to date. No action needed."))
        if status.hasUpstream {
            if ahead && behind {
                return hint(String(localized: "Sync ref"), String(localized: "Branch has diverged from upstream. Rebase/merge first."))
            }
            if behind { return GitQuickAction(label: String(localized: "Pull"), kind: .pull, disabled: false) }
            if ahead {
                return openPullRequest || onDefault ? run(pushLabel, .push)
                    : run(String(localized: "Push & create PR"), .createPullRequest)
            }
            if openPullRequest { return upToDate }
            if aheadOfDefault && !onDefault { return run(String(localized: "Create PR"), .createPullRequest) }
            return upToDate
        }
        if status.hasPrimaryRemote {
            if ahead {
                return openPullRequest || onDefault ? run(pushLabel, .push)
                    : run(String(localized: "Push & create PR"), .createPullRequest)
            }
            if openPullRequest { return upToDate }
            return hint(pushLabel, String(localized: "No local commits to push."))
        }
        return GitQuickAction(label: String(localized: "Publish repository"), kind: .publish, disabled: false)
    }
}

/// A row of the chevron menu (`buildMenuItems`).
struct GitActionMenuItem: Equatable, Identifiable {
    enum ID: String { case commit, push, pullRequest = "pr" }

    let id: ID
    let label: String
    let disabled: Bool

    /// Commit opens the commit dialog when there are changes; Push and Create PR need a branch that is not behind,
    /// with something to send and somewhere to send it. Without a remote only Commit is offered, and a branch that
    /// already has an open pull request offers no Create PR.
    static func items(_ status: GitActionsStatus?, busy: Bool) -> [Self] {
        guard let status else { return [] }
        let onBranch = status.refName != nil
        let behind = status.behindCount > 0
        let aheadOfDefault = status.aheadOfDefaultCount > 0
        let canPublishBranch = status.hasPrimaryRemote && !status.hasUpstream
        let commit = Self(id: .commit, label: GitQuickAction.commitLabel, disabled: busy || !status.hasWorkingTreeChanges)
        guard status.hasPrimaryRemote else { return [commit] }
        let canPush = !busy && onBranch && !behind && status.aheadCount > 0 && (status.hasUpstream || canPublishBranch)
        let push = Self(id: .push, label: GitQuickAction.pushLabel, disabled: !canPush)
        if status.hasOpenPullRequest { return [commit, push] }
        let canOpen = !busy && onBranch && aheadOfDefault && !behind && (status.hasUpstream || canPublishBranch)
        return [commit, push, Self(id: .pullRequest, label: String(localized: "Create PR"), disabled: !canOpen)]
    }

    /// `getMenuActionDisabledReason`: the tooltip of a disabled row.
    func disabledReason(_ status: GitActionsStatus?, busy: Bool) -> String? {
        guard disabled else { return nil }
        if busy { return String(localized: "Git action in progress.") }
        guard let status else { return String(localized: "Git status is unavailable.") }
        let onBranch = status.refName != nil
        let behind = status.behindCount > 0
        let noRemote = !status.hasUpstream && !status.hasPrimaryRemote
        switch id {
        case .commit:
            return status.hasWorkingTreeChanges ? String(localized: "Commit is currently unavailable.")
                : String(localized: "Worktree is clean. Make changes before committing.")
        case .push:
            guard onBranch else { return String(localized: "Detached HEAD: check out a branch before pushing.") }
            if behind { return String(localized: "Branch is behind upstream. Pull/rebase before pushing.") }
            if noRemote { return String(localized: "Add an \"origin\" remote before pushing.") }
            return status.aheadCount > 0 ? String(localized: "Push is currently unavailable.")
                : String(localized: "No local commits to push.")
        case .pullRequest:
            guard onBranch else {
                return String(localized: "Detached HEAD: check out a branch before creating a pull request.")
            }
            if noRemote { return String(localized: "Add an \"origin\" remote before creating a pull request.") }
            if status.aheadOfDefaultCount <= 0 { return String(localized: "No local commits to include in a pull request.") }
            return behind ? String(localized: "Branch is behind upstream. Pull/rebase before creating a pull request.")
                : String(localized: "Create pull request is currently unavailable.")
        }
    }

    /// `hasMenuContent`: the chevron opens only when a row can be chosen, the repository can be published or a
    /// notice has something to say.
    static func menuHasContent(_ items: [Self], notice: GitActionsMenuNotice?, statusError: String?,
                               canPublish: Bool = false) -> Bool {
        canPublish || notice != nil || statusError != nil || items.contains { !$0.disabled }
    }

    /// "Publish repository...": a repository with no remote yet.
    static func canPublish(_ status: GitActionsStatus?) -> Bool {
        guard let status else { return false }
        return status.isRepo && !status.hasPrimaryRemote
    }
}

/// The warning line under the menu rows.
enum GitActionsMenuNotice: Equatable {
    case detached
    case behind

    init?(_ status: GitActionsStatus?) {
        guard let status else { return nil }
        if status.refName == nil {
            self = .detached
        } else if !status.hasWorkingTreeChanges && status.behindCount > 0 && status.aheadCount == 0 {
            self = .behind
        } else {
            return nil
        }
    }

    var text: String {
        switch self {
        case .detached:
            String(localized: "Detached HEAD: create and check out a branch to enable push and pull request actions.")
        case .behind: String(localized: "Behind upstream. Pull/rebase first.")
        }
    }
}

/// The dialog before an action pushes to the default branch (`resolveDefaultBranchActionDialogCopy`).
struct GitDefaultBranchConfirmation: Identifiable, Equatable {
    let id = UUID()
    let action: GitStackedAction
    let branch: String
    let includesCommit: Bool
    let hasWorkingTreeChanges: Bool
    var commitMessage: String?
    var filePaths: [String]?

    var title: String {
        switch action {
        case .push, .commitPush:
            includesCommit ? String(localized: "Commit & push to default ref?") : String(localized: "Push to default ref?")
        default:
            includesCommit ? String(localized: "Commit, push & create PR from default ref?")
                : String(localized: "Push & create PR from default ref?")
        }
    }

    var message: String {
        switch action {
        case .push, .commitPush:
            includesCommit
                ? String(localized: "This action will commit and push changes on \"\(branch)\". You can continue on this ref or create a feature ref and run the same action there.")
                : String(localized: "This action will push local commits on \"\(branch)\". You can continue on this ref or create a feature ref and run the same action there.")
        default:
            includesCommit
                ? String(localized: "This action will commit, push, and create a pull request on \"\(branch)\". You can continue on this ref or create a feature ref and run the same action there.")
                : String(localized: "This action will push local commits and create a pull request on \"\(branch)\". You can continue on this ref or create a feature ref and run the same action there.")
        }
    }

    var continueLabel: String {
        switch action {
        case .push, .commitPush:
            includesCommit ? String(localized: "Commit & push to \(branch)") : String(localized: "Push to \(branch)")
        default:
            includesCommit ? String(localized: "Commit, push & create PR") : String(localized: "Push & create PR")
        }
    }

    /// `resolveFeatureBranchBlocker`: a feature branch is named after the commit, so it needs changes to commit.
    var featureBranchBlocker: String? {
        guard hasWorkingTreeChanges else {
            return String(localized: "There are no changes to commit, so a feature branch can't be named. Create a branch yourself or continue on \(branch).")
        }
        guard action == .push || action == .createPullRequest else { return nil }
        return String(localized: "This action doesn't commit your changes, so a feature branch can't be named. Create a branch yourself or continue on \(branch).")
    }
}

/// What the running row shows: the phase, when it started and the last line Git printed.
struct GitActionProgress: Equatable {
    enum Operation: Equatable { case action, pull }

    let operation: Operation
    var label: String
    var phaseStartedAt: Date
    var lastOutputLine: String?

    /// `resolveRunningProgress`: the pull says it is pulling and shows no output.
    var output: String? { operation == .pull ? nil : lastOutputLine }

    /// `formatElapsed`: "12s" under a minute, then "3m 4s".
    static func elapsed(since start: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        if seconds < 60 { return String(localized: "\(seconds)s") }
        return String(localized: "\(seconds / 60)m \(seconds % 60)s")
    }

    /// The last non-empty line of a chunk of command output, shortened like T3 Code's progress text.
    static func lastLine(of text: String) -> String? {
        let line = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        guard let line else { return nil }
        return line.count <= 500 ? line : String(line.prefix(500))
    }
}

/// The ten-second success row.
struct GitActionSuccess: Equatable {
    static let duration: TimeInterval = 10

    let title: String
    var description: String?
    let expiresAt: Date
}

/// T3 Code's branch names for "Commit on new branch" and "Check out feature branch & continue"
/// (`sanitizeFeatureBranchName`, `resolveAutoFeatureBranchName`).
enum GitFeatureBranch {
    static let fallback = "feature/update"

    /// `sanitizeBranchFragment`: lowercase ASCII, digits, `/`, `_` and `-`, at most 64 characters.
    static func fragment(_ raw: String) -> String {
        var text = raw.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        text.removeAll { "'\"`".contains($0) }
        text = text.replacing(#/^[./\s_-]+|[./\s_-]+$/#, with: "")
        text = text.replacing(#/[^a-z0-9/_-]+/#, with: "-")
        text = text.replacing(#//+/#, with: "/")
        text = text.replacing(#/-+/#, with: "-")
        text = text.replacing(#/^[./_-]+|[./_-]+$/#, with: "")
        text = String(text.prefix(64))
        text = text.replacing(#/[./_-]+$/#, with: "")
        return text.isEmpty ? "update" : text
    }

    /// A name with a folder, `feature/` when the fragment has none.
    static func sanitized(_ raw: String) -> String {
        let fragment = fragment(raw)
        return fragment.contains("/") ? fragment : "feature/" + fragment
    }

    /// The preferred name, with `-2`, `-3`… on each part that collides with an existing branch, so the branch
    /// neither exists already nor sits where an existing branch is a folder.
    static func resolve(existing: [String], preferred: String?) -> String {
        let trimmed = preferred?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let base = sanitized(trimmed.isEmpty ? fallback : trimmed)
        let names = existing.map { $0.lowercased() }
        let taken = Set(names)
        let parts = base.split(separator: "/").map(String.init)
        var resolved = ""
        for (index, part) in parts.enumerated() {
            let stem = resolved.isEmpty ? part : resolved + "/" + part
            var candidate = stem
            var suffix = 2
            while taken.contains(candidate)
                    || (index == parts.count - 1 && names.contains { $0.hasPrefix(candidate + "/") }) {
                candidate = "\(stem)-\(suffix)"
                suffix += 1
            }
            resolved = candidate
        }
        return resolved
    }
}

/// `parseCustomCommitMessage`: the first line is the subject, the rest the body.
struct GitCommitMessage: Equatable {
    let subject: String
    let body: String

    init?(_ raw: String) {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        let first = lines.removeFirst().trimmingCharacters(in: .whitespaces)
        guard !first.isEmpty else { return nil }
        subject = first
        body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var text: String { body.isEmpty ? subject : subject + "\n\n" + body }
}

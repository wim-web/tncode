import SwiftUI

enum PullRequestDetailTab: String, CaseIterable {
    case summary, guide, timeline, code

    var title: String {
        switch self {
        case .summary: String(localized: "Summary")
        case .guide: String(localized: "Guide")
        case .timeline: String(localized: "Timeline")
        case .code: String(localized: "Code")
        }
    }
}

struct PullRequestPanelLink: Equatable {
    enum Destination: Equatable {
        case overview, checks, timeline, code(commit: String?), web
    }

    let reference: GitHubPullRequestReference
    let url: URL
    let destination: Destination

    init?(_ url: URL) {
        guard let link = GitHubPullRequestReference.webLink(url.absoluteString) else { return nil }
        reference = link.reference
        self.url = url
        let fragment = GitHubPullRequestReference.normalizedAnchor(in: url) ?? ""
        let path = link.subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if fragment.wholeMatch(of: #/diff-[0-9a-f]+(?:[lr][1-9][0-9]*(?:-[lr][1-9][0-9]*)?)?/#) != nil {
            destination = .code(commit: Self.commit(in: path))
        } else if fragment.wholeMatch(of: #/(?:issuecomment-|pullrequestreview-|discussion_r|commitcomment-|event-|comment-)[0-9]+/#) != nil {
            destination = .timeline
        } else {
            switch path {
            case "": destination = .overview
            case "checks": destination = .checks
            case "commits": destination = .timeline
            case "files", "changes": destination = .code(commit: nil)
            default:
                if let commit = Self.commit(in: path) { destination = .code(commit: commit) }
                else { destination = .web }
            }
        }
    }

    private static func commit(in path: String) -> String? {
        path.wholeMatch(of: #/commits\/([0-9a-fA-F]{40})/#).map { String($0.1).lowercased() }
    }

    var panel: WorkspacePanelTab {
        destination == .web ? .browser : .pullRequest(reference)
    }
}

@MainActor
final class PullRequestPanelSession: ObservableObject {
    struct Reveal: Identifiable {
        enum Target {
            case url(PullRequestPanelLink)
            case file(String, line: Int?, side: PullRequestLineComment.Side)
            case commit(String)
        }
        let id = UUID()
        let target: Target
        let code: PullRequestCodeReveal?

        init(target: Target) {
            self.target = target
            switch target {
            case .url(let link):
                if case .code = link.destination { code = .init(url: link.url) } else { code = nil }
            case let .file(path, line, side):
                code = .init(path: path, line: line, side: side)
            case let .commit(oid):
                code = .init(commit: oid)
            }
        }
    }

    @Published var tab: PullRequestDetailTab = .summary
    @Published private(set) var reveal: Reveal?
    @Published private(set) var commit: String?
    let draft: PullRequestReviewDraft
    let activity: PullRequestActivitySession
    let code: PullRequestCodeSession
    private var snapshot: (details: GitHubPullRequestDetails, directory: String, loaded: ContinuousClock.Instant)?
    private var pending: (id: UUID, reference: GitHubPullRequestReference, directory: String,
                          task: Task<GitHubPullRequestDetails, Error>)?
    private(set) var presentations = 0
    var codeReveal: PullRequestCodeReveal? { reveal?.code }
    var revealURL: URL? {
        if case .url(let link) = reveal?.target { return link.url }
        return nil
    }

    init(draft: PullRequestReviewDraft) {
        self.draft = draft
        let code = PullRequestCodeSession()
        self.code = code
        activity = PullRequestActivitySession(didWrite: code.invalidateAnnotations)
        countChanges(as: "PullRequestPanelSession change")
    }

    func presented() { presentations += 1 }
    func dismissed() { presentations -= 1 }

    func cachedDetails(_ reference: GitHubPullRequestReference, in reader: GitHubReader) -> GitHubPullRequestDetails? {
        guard let snapshot, snapshot.details.reference == reference, snapshot.directory == reader.directory,
              snapshot.loaded.duration(to: .now) < .seconds(30) else { return nil }
        return snapshot.details
    }

    func read(_ reference: GitHubPullRequestReference, in reader: GitHubReader, refresh: Bool = false) async throws -> GitHubPullRequestDetails {
        if !refresh {
            if let pending, pending.reference == reference, pending.directory == reader.directory {
                return try await pending.task.value
            }
            if let details = cachedDetails(reference, in: reader) { return details }
        }
        pending?.task.cancel()
        let id = UUID()
        let task = Task {
            let details = try await reader.linkedPullRequestDetails(for: reference)
            try Task.checkCancellation()
            if refresh || snapshot != nil { invalidateTabs() }
            snapshot = (details, reader.directory, .now)
            return details
        }
        pending = (id, reference, reader.directory, task)
        defer { if pending?.id == id { pending = nil } }
        return try await task.value
    }

    func invalidateTabs() {
        code.invalidate()
        activity.invalidateRead()
    }

    fileprivate func releaseCachedReads() {
        pending?.task.cancel()
        pending = nil
        snapshot = nil
        invalidateTabs()
    }

    func open(_ link: PullRequestPanelLink) {
        switch link.destination {
        case .overview:
            guard link.url.fragment != nil else { return }
            tab = .summary
        case .checks: tab = .summary
        case .timeline: tab = .timeline
        case .code(let sha):
            commit = sha
            tab = .code
        case .web: return
        }
        navigate(to: .url(link))
    }

    func openFile(_ path: String, line: Int?, side: PullRequestLineComment.Side) {
        commit = nil
        tab = .code
        navigate(to: .file(path, line: line, side: side))
    }

    func openCommit(_ sha: String) {
        commit = sha
        navigate(to: .commit(sha))
        tab = .code
    }

    private func navigate(to target: Reveal.Target) {
        let next = Reveal(target: target)
        if let codeReveal = next.code { code.revealCached(codeReveal) }
        reveal = next
    }
}

@MainActor
final class PullRequestPanelSessions {
    private struct Key: Hashable {
        let project: UUID
        let reference: GitHubPullRequestReference
    }

    private let root: URL
    private var drafts: [Key: PullRequestReviewDraft] = [:]
    private var panels: [UUID?: [Key: PullRequestPanelSession]] = [:]
    private var recent: [PullRequestPanelSession] = []

    init(root: URL) { self.root = root }

    func session(for reference: GitHubPullRequestReference, in scope: ThreadGitHubScope) -> PullRequestPanelSession {
        session(for: reference, project: scope.projectID, thread: scope.threadID)
    }

    func session(for reference: GitHubPullRequestReference, project: UUID, thread: UUID?) -> PullRequestPanelSession {
        let key = Key(project: project, reference: reference)
        let panel: PullRequestPanelSession
        if let existing = panels[thread]?[key] {
            panel = existing
        } else {
            let file = root.appending(path: "pull-request-reviews/\(project)/\(reference.repository.slug)/\(reference.number).json")
            let draft = drafts[key] ?? PullRequestReviewDraft(file: file)
            drafts[key] = draft
            panel = PullRequestPanelSession(draft: draft)
            panels[thread, default: [:]][key] = panel
        }
        if recent.last !== panel {
            recent.removeAll { $0 === panel }
            recent.append(panel)
            if recent.count > 8, let oldest = recent.firstIndex(where: { $0 !== panel && $0.presentations == 0 }) {
                recent.remove(at: oldest).releaseCachedReads()
            }
        }
        return panel
    }
}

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
        let fragment = (url.fragment(percentEncoded: false) ?? "").lowercased()
        let path = link.subpath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if fragment.wholeMatch(of: #/diff-[0-9a-f]+(?:[lr][1-9][0-9]*(?:-[lr][1-9][0-9]*)?)?/#) != nil {
            destination = .code(commit: Self.commit(in: path))
        } else if fragment.wholeMatch(of: #/(?:(?:issuecomment-|pullrequestreview-|discussion_r|r|commitcomment-|event-|comment-)[0-9]+|discussion-diff-[0-9]+(?:[lr][0-9]+(?:-[lr][0-9]+)?)?)/#) != nil {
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
            }
        }
    }

    @Published var tab: PullRequestDetailTab = .summary
    @Published private(set) var reveal: Reveal?
    @Published private(set) var commit: String?
    let draft: PullRequestReviewDraft
    let activity = PullRequestActivitySession()
    var codeReveal: PullRequestCodeReveal? { reveal?.code }
    var revealURL: URL? {
        if case .url(let link) = reveal?.target { return link.url }
        return nil
    }

    init(draft: PullRequestReviewDraft) { self.draft = draft }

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
        reveal = .init(target: .url(link))
    }

    func openFile(_ path: String, line: Int?, side: PullRequestLineComment.Side) {
        commit = nil
        tab = .code
        reveal = .init(target: .file(path, line: line, side: side))
    }

    func openCommit(_ sha: String) {
        commit = sha
        reveal = nil
        tab = .code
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

    init(root: URL) { self.root = root }

    func session(for reference: GitHubPullRequestReference, in scope: ThreadGitHubScope) -> PullRequestPanelSession {
        session(for: reference, project: scope.projectID, thread: scope.threadID)
    }

    func session(for reference: GitHubPullRequestReference, project: UUID, thread: UUID?) -> PullRequestPanelSession {
        let key = Key(project: project, reference: reference)
        if let panel = panels[thread]?[key] { return panel }
        let file = root.appending(path: "pull-request-reviews/\(project)/\(reference.repository.slug)/\(reference.number).json")
        let draft = drafts[key] ?? PullRequestReviewDraft(file: file)
        drafts[key] = draft
        let panel = PullRequestPanelSession(draft: draft)
        panels[thread, default: [:]][key] = panel
        return panel
    }
}

import SwiftUI

enum PullRequestThreadHandoff {
    static let conflicts = """
    Resolve the pull request’s merge conflicts against its base branch using the repository’s conventions.
    Verify the result locally and report the changes before publishing.
    """
}

struct PullRequestPanelActions {
    var addToChat: ((String) -> Void)?
    var startThread: ((String) -> Void)?
    var openFile: ((String, Int?) -> Void)?
    var openDiffLine: ((String, Int, PullRequestLineComment.Side) -> Void)?
    var openCommit: ((String) -> Void)?
    var openReview: (() -> Void)?
    var openDiscussion: ((URL) -> Void)?
}

private struct PullRequestPanelActionsKey: EnvironmentKey {
    static let defaultValue = PullRequestPanelActions()
}

extension EnvironmentValues {
    var pullRequestPanelActions: PullRequestPanelActions {
        get { self[PullRequestPanelActionsKey.self] }
        set { self[PullRequestPanelActionsKey.self] = newValue }
    }
}

struct PullRequestLineComment: Codable, Identifiable, Equatable {
    enum Side: String, Codable { case left = "LEFT", right = "RIGHT" }
    let id: UUID
    let headOID: String
    let path: String
    let line: Int
    let side: Side
    var startLine: Int?
    var startSide: Side?
    var body: String
}

@MainActor
final class PullRequestReviewDraft: ObservableObject {
    private struct Saved: Codable {
        let body: String
        let comments: [PullRequestLineComment]
    }
    private let file: URL?
    @Published var body = "" { didSet { if body != oldValue { save() } } }
    @Published var comments: [PullRequestLineComment] = [] { didSet { if comments != oldValue { save() } } }
    @Published private(set) var storageError: String?

    init(file: URL? = nil) {
        self.file = file
        guard let file else { return }
        do {
            let saved = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: file))
            body = saved.body
            comments = saved.comments
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        } catch {
            storageError = error.localizedDescription
        }
        countChanges(as: "PullRequestReviewDraft change")
    }

    private func save() {
        guard let file else { return }
        do {
            if body.isEmpty && comments.isEmpty {
                try FileManager.default.removeItem(at: file)
            } else {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(Saved(body: body, comments: comments)).write(to: file, options: .atomic)
            }
            storageError = nil
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            storageError = nil
        } catch {
            storageError = error.localizedDescription
        }
    }
}

private struct PullRequestWorkspaceKey: EnvironmentKey {
    static let defaultValue: WorkspaceModel? = nil
}

extension EnvironmentValues {
    var pullRequestWorkspace: WorkspaceModel? {
        get { self[PullRequestWorkspaceKey.self] }
        set { self[PullRequestWorkspaceKey.self] = newValue }
    }
}

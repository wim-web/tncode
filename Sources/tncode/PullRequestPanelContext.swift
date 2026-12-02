import SwiftUI

struct PullRequestPanelActions {
    var addToChat: ((String) -> Void)?
    var startThread: ((String) -> Void)?
    var openFile: ((String, Int?) -> Void)?
    var openCommit: ((String) -> Void)?
    var openReview: (() -> Void)?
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
    @Published var body = ""
    @Published var comments: [PullRequestLineComment] = []
    @Published var isPresented = false
}

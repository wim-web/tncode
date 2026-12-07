import SwiftUI

/// Everything a transcript message row shows that comes from outside the row. The workspace view's body runs again
/// for any change to the model, a typed key among them, and a row whose inputs are equal keeps what it built.
struct TranscriptRowInputs: Equatable {
    struct ForkLink: Equatable {
        let threadID: UUID
        let title: String
        let canOpen: Bool
    }

    let message: ChatMessage
    let index: Int
    let endsTurn: Bool
    /// The find match this row shows, which also makes it the selected row.
    let selection: ThreadFindSession.Selection?
    let progressExpanded: Bool
    let laneWidth: CGFloat
    let threadID: UUID
    let threadArchived: Bool
    /// The link back to the conversation this thread was forked from, shown under the message it was forked at.
    let source: ForkLink?
    let forks: [ForkLink]
    let canFork: Bool
    let agentProvider: Bool
    /// The handoffs the message's turn started with, with the model names resolved.
    let handoffs: [TranscriptHandoffRow.Content]
    /// The message's turn is still running, so a compaction it started reads as compacting.
    private(set) var compacting = false
    /// The palette and type scale the workspace view reads from its environment and passes into the row.
    let colorScheme: ColorScheme
    let themes: T3ThemeChoice
    let typography: T3Typography
}

extension TranscriptRowInputs {
    func compacting(_ value: Bool) -> TranscriptRowInputs {
        var inputs = self
        inputs.compacting = value
        return inputs
    }
}

/// Builds its content from `inputs` and builds it again only when they change. The content reads nothing else from
/// the view that makes it, except state that its actions read when they run.
struct TranscriptMessageRow<Content: View>: View, Equatable {
    let inputs: TranscriptRowInputs
    @ViewBuilder let content: (TranscriptRowInputs) -> Content

    var body: some View {
        let _ = DiagnosticActivity.shared.count("TranscriptMessageRow.body")
        content(inputs)
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.inputs == rhs.inputs }
}

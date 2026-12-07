import SwiftUI

/// T3 Code's ContextCompactionRow: a hairline on each side of a 12pt muted line with the minimize glyph, for a
/// compaction an agent finished in a turn and for the `/compact` the app sent on its own while the thread sat idle.
struct TranscriptCompactionRow: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("TranscriptCompactionRow.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 12) {
            Rectangle().fill(palette.border.opacity(0.7)).frame(height: 1)
            HStack(spacing: 6) {
                LucideIcon(.minimize2, size: 12).accessibilityHidden(true)
                Text(verbatim: text).lineLimit(1).truncationMode(.tail)
            }
            .layoutPriority(1)
            Rectangle().fill(palette.border.opacity(0.7)).frame(height: 1)
        }
        .t3Font(size: 12)
        .foregroundStyle(palette.mutedForeground)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: text))
    }
}

extension TranscriptCompactionRow {
    /// Whether the message shows only as its compaction, as T3 Code shows a `/compact` message: one the app sent on its
    /// own, or one whose turn finished a compaction.
    static func replacesMessage(_ message: ChatMessage) -> Bool {
        guard message.role == .user else { return false }
        if message.idleCompaction != nil { return true }
        return IdleCompaction.isCommand(message.text, attachments: message.attachments?.count ?? 0) &&
            !(message.compactions ?? []).isEmpty
    }

    /// The lines of the message's compactions: each one its turn finished, else, for a `/compact` the app sent, the
    /// compaction still running (`active`) or one that ended without finishing.
    static func lines(for message: ChatMessage, active: Bool) -> [String] {
        let compactions = message.compactions ?? []
        if !compactions.isEmpty { return compactions.map { $0.text(reason: message.idleCompaction) } }
        guard let reason = message.idleCompaction else { return [] }
        return [active ? reason.activeTitle : String(localized: "Context compaction")]
    }
}

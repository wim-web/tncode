import SwiftUI

/// The Automations section's row (T3 Code's ThreadAutomationsSection item): a calendar clock with the last run's
/// status dot, the task's name over its schedule, then edit, run now and a switch that pauses or resumes it.
struct ThreadAutomationRow: View {
    let task: AutomationTask
    let status: AutomationRunStatus
    let edit: () -> Void
    /// Nil for a task that runs on a GitHub event, which cannot run by hand.
    let run: (() -> Void)?
    let setEnabled: (Bool) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadAutomationRow.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 10) {
            LucideIcon(.calendarClock)
                .foregroundStyle(palette.mutedForeground)
                .frame(width: 16, height: 16)
                .overlay(alignment: .topTrailing) {
                    Circle().fill(dot(palette)).frame(width: 6, height: 6).offset(x: 4, y: -4)
                }
                .accessibilityHidden(true)
            // The next run's distance stays current while the card is open.
            TimelineView(.periodic(from: .now, by: 30)) { context in
                let subtitle = task.subtitle(now: context.date)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: task.title)
                        .t3Font(size: 14, weight: .medium)
                        .foregroundStyle(palette.foreground.opacity(0.8))
                    Text(verbatim: subtitle)
                        .t3Font(size: 11)
                        .foregroundStyle(palette.mutedForeground)
                }
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .help(Text(verbatim: task.title + "\n" + subtitle))
            }
            Button(action: edit) { LucideIcon(.pencil, size: 14) }
                .buttonStyle(T3IconButtonStyle(size: 24))
                .help(Text("Edit automation"))
                .accessibilityLabel(Text("Edit \(task.title)"))
                .accessibilityIdentifier("details-automation-edit-\(task.id)")
            if let run {
                Button(action: run) { LucideIcon(.play, size: 14) }
                    .buttonStyle(T3IconButtonStyle(size: 24))
                    .disabled(status == .running)
                    .help(Text("Run now"))
                    .accessibilityLabel(Text("Run \(task.title) now"))
                    .accessibilityIdentifier("details-automation-run-\(task.id)")
            }
            Toggle("", isOn: Binding(get: { task.enabled }, set: setEnabled))
                .toggleStyle(T3SwitchStyle())
                .accessibilityLabel(task.enabled ? Text("Pause \(task.title)") : Text("Resume \(task.title)"))
                .accessibilityIdentifier("details-automation-enabled-\(task.id)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    /// ThreadAutomationsSection's status dot colors.
    private func dot(_ palette: T3Palette) -> Color {
        switch status {
        case .never: palette.mutedForeground.opacity(0.4)
        case .running: palette.info
        case .succeeded: palette.success
        case .failed: palette.destructive
        }
    }
}

/// The hover link under a message a scheduled task posted (T3 Code's Open automation): 12pt muted text that
/// underlines on hover and opens the task in Settings › Scheduled tasks.
struct OpenAutomationLink: View {
    let open: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("OpenAutomationLink.body")
        Button(action: open) {
            Text("Open automation")
                .t3Font(size: 12)
                .underline(hovering)
                .foregroundStyle(T3Palette(colorScheme, t3Themes).mutedForeground)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

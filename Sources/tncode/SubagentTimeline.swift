import SwiftUI

/// A subagent in its parent's timeline (T3 Code's subagent turn item): a task the app delegated, or one of the
/// agent's own subagents.
struct SubagentTimelineItem: Identifiable {
    let id: String
    let title: String
    /// The provider whose logo stands for the subagent; nil shows a bot.
    let provider: Provider?
    let status: SubagentCardStatus
    var progress: String?
    var result: String?
    var startedAt: Date?
    var completedAt: Date?
    /// The linked environment a remote subagent runs on.
    var environmentLabel: String?
    /// Opens the subagent's thread, or its page on a linked environment; `flipped` asks for the other place than
    /// Settings › Chat names. Nil when there is nothing to open.
    var open: ((_ flipped: Bool) -> Void)?
    var hoverCard: (() -> AnyView)?
}

/// What T3 Code's subagent rows and groups say about their subagents.
enum SubagentTimeline {
    /// The row's status label (T3 Code's subagent status labels in the timeline).
    static func label(_ status: SubagentCardStatus) -> String {
        switch status {
        case .pending: String(localized: "Queued")
        case .running: String(localized: "Running")
        case .waiting: String(localized: "Waiting")
        case .idle: String(localized: "Idle · resumable")
        case .completed: String(localized: "Completed")
        case .failed: String(localized: "Failed")
        case .cancelled, .interrupted: String(localized: "Stopped")
        }
    }

    static func dot(_ status: SubagentCardStatus, _ palette: T3Palette) -> Color {
        switch status {
        case .pending, .running, .waiting: palette.info
        case .idle: palette.mutedForeground.opacity(0.5)
        case .completed: palette.success
        case .failed: palette.destructive
        case .cancelled, .interrupted: palette.mutedForeground.opacity(0.6)
        }
    }

    /// The group's summary, as T3 Code counts its subagents: "2 working · 1 done", then failed, stopped and idle.
    static func summary(_ statuses: [SubagentCardStatus]) -> String {
        var working = 0, done = 0, failed = 0, stopped = 0, idle = 0
        for status in statuses {
            switch status {
            case .pending, .running, .waiting: working += 1
            case .completed: done += 1
            case .failed: failed += 1
            case .idle: idle += 1
            case .cancelled, .interrupted: stopped += 1
            }
        }
        return [
            working > 0 ? String(localized: "\(working) working") : nil,
            done > 0 ? String(localized: "\(done) done") : nil,
            failed > 0 ? String(localized: "\(failed) failed") : nil,
            stopped > 0 ? String(localized: "\(stopped) stopped") : nil,
            idle > 0 ? String(localized: "\(idle) idle") : nil,
        ].compactMap { $0 }.joined(separator: " · ")
    }

    static func isActive(_ statuses: [SubagentCardStatus]) -> Bool { statuses.contains(where: \.isWorking) }

    /// T3 Code's subagent snippet: Markdown links as their text, no backticks or list bullets, whitespace as single
    /// spaces; nil for nothing, or for a child's bare "ended with status" notice.
    static func snippet(_ text: String?) -> String? {
        guard let text, text.range(of: #"^Child task ended with status\b"#, options: [.regularExpression, .caseInsensitive]) == nil
        else { return nil }
        let full = NSRange(text.startIndex..., in: text)
        var value = linkPattern.stringByReplacingMatches(in: text, range: full, withTemplate: "$1")
        value = value.replacingOccurrences(of: "`", with: "")
        value = bulletPattern.stringByReplacingMatches(in: value, range: NSRange(value.startIndex..., in: value), withTemplate: "")
        value = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return value.isEmpty ? nil : value
    }

    private static let linkPattern = try! NSRegularExpression(
        pattern: #"!?\[([^\]]+)\]\((?:\\.|[^\\()]|\((?:\\.|[^\\()])*\))*\)"#)
    private static let bulletPattern = try! NSRegularExpression(pattern: #"^[ \t]*[-*][ \t]+"#, options: .anchorsMatchLines)

    /// The row's second line: a finished subagent's result before its progress, a working one's progress first.
    static func line(_ item: SubagentTimelineItem) -> String? {
        let result = item.result?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let progress = item.progress?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        return snippet(item.status.isWorking ? progress ?? result : result ?? progress)
    }

    /// AgentElapsed: the time since it started while it works, its run time once settled.
    static func elapsed(status: SubagentCardStatus, startedAt: Date?, completedAt: Date?, now: Date) -> TimeInterval? {
        ThreadLineage.elapsed(startedAt: startedAt, completedAt: completedAt, settled: !status.isWorking, now: now)
    }

    /// The group's elapsed time (T3 Code's group agent): from the first start, running while any subagent works,
    /// else to the last finish once every one has finished.
    static func groupElapsed(_ items: [SubagentTimelineItem], now: Date) -> TimeInterval? {
        guard let started = items.compactMap(\.startedAt).min() else { return nil }
        if isActive(items.map(\.status)) { return now.timeIntervalSince(started) }
        guard items.allSatisfy({ $0.completedAt != nil }), let ended = items.compactMap(\.completedAt).max() else { return nil }
        return ended.timeIntervalSince(started)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// The subagents that started after one message of the parent: one row alone, or T3 Code's collapsible group with
/// stacked avatars, a summary and the total time once there are several.
struct SubagentTimelineView: View {
    let items: [SubagentTimelineItem]
    @State private var expanded = false
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SubagentTimelineView.body")
        Group {
            if items.count == 1, let item = items.first {
                SubagentTimelineRow(item: item)
            } else {
                group
            }
        }
        .padding(.bottom, 12)
    }

    private var group: some View {
        let _ = DiagnosticActivity.shared.count("SubagentTimelineView.group")
        let palette = T3Palette(colorScheme, t3Themes)
        let statuses = items.map(\.status)
        let active = SubagentTimeline.isActive(statuses)
        let failed = statuses.contains(.failed)
        let title = String(localized: "\(items.count) subagents")
        let summary = SubagentTimeline.summary(statuses)
        return VStack(alignment: .leading, spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 10) {
                    HStack(spacing: -6) {
                        ForEach(items.prefix(3)) { item in
                            SubagentAvatar(provider: item.provider, status: nil)
                        }
                        if items.count > 3 {
                            Text(verbatim: "+\(items.count - 3)")
                                .t3Font(size: 10, weight: .medium)
                                .foregroundStyle(palette.mutedForeground)
                                .frame(width: 24, height: 24)
                                .background(palette.muted, in: Circle())
                                .overlay { Circle().strokeBorder(palette.canvas, lineWidth: 2) }
                        }
                    }
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: title).t3Font(size: 12, weight: .semibold)
                        Text(verbatim: summary)
                            .t3Font(size: 10)
                            .foregroundStyle(active ? palette.info : failed ? palette.destructive : palette.mutedForeground)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    SubagentElapsedText(active: active) { SubagentTimeline.groupElapsed(items, now: $0) }
                    LucideIcon(.chevronDown, size: 14)
                        .foregroundStyle(palette.mutedForeground)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .foregroundStyle(expanded || active ? palette.foreground : palette.mutedForeground)
                .opacity(expanded || active || hovering ? 1 : 0.55)
                .padding(.vertical, 8)
                .padding(.trailing, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityValue(Text(verbatim: summary))
            .accessibilityAddTraits(expanded ? .isSelected : [])
            .accessibilityIdentifier("subagent-group")
            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(items) { SubagentTimelineRow(item: $0) }
                }
                .padding(4)
                .background(palette.card.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border.opacity(0.6)) }
                .padding(.vertical, 4)
            }
        }
    }
}

/// T3 Code's subagent row: the provider's avatar with a status dot, the title over its progress or result (or its
/// status), the status beside a line of output unless it completed, the elapsed time, and a chevron when it opens.
struct SubagentTimelineRow: View {
    let item: SubagentTimelineItem
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SubagentTimelineRow.body")
        if let card = item.hoverCard {
            row.t3HoverCard(placement: T3PopupPlacement(side: .leading), content: card)
        } else {
            row
        }
    }

    @ViewBuilder
    private var row: some View {
        let _ = DiagnosticActivity.shared.count("SubagentTimelineRow.row")
        if let open = item.open {
            Button { open(SideThreadOpenTarget.flips(NSApp.currentEvent)) } label: { content }
                .buttonStyle(.plain)
                .onMiddleClick { open(true) }
                .accessibilityLabel(Text("Open \(item.title)"))
                .accessibilityValue(Text(verbatim: SubagentTimeline.label(item.status)))
                .accessibilityIdentifier("subagent-row-\(item.id)")
        } else {
            content
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("subagent-row-\(item.id)")
        }
    }

    private var content: some View {
        let _ = DiagnosticActivity.shared.count("SubagentTimelineRow.content")
        let palette = T3Palette(colorScheme, t3Themes)
        let failed = item.status == .failed
        let tone = failed ? palette.destructive : palette.mutedForeground
        let label = SubagentTimeline.label(item.status)
        let line = SubagentTimeline.line(item)
        return HStack(spacing: 10) {
            SubagentAvatar(provider: item.provider, status: item.status)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: item.title)
                        .t3Font(size: 12, weight: .medium)
                        .foregroundStyle(palette.foreground)
                        .lineLimit(1)
                    if let environment = item.environmentLabel {
                        Text("on \(environment)")
                            .t3Font(size: 12)
                            .foregroundStyle(palette.mutedForeground)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                Text(verbatim: line ?? label)
                    .t3Font(size: 11)
                    .foregroundStyle(tone)
                    .lineLimit(1)
                    // A path reads from both ends.
                    .truncationMode(line.map { $0.contains("/") && !$0.contains(" ") } == true ? .middle : .tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if line != nil, item.status != .completed {
                Text(verbatim: label)
                    .t3Font(size: 12)
                    .foregroundStyle(tone)
                    .fixedSize()
            }
            SubagentElapsedText(active: item.status.isWorking) {
                SubagentTimeline.elapsed(status: item.status, startedAt: item.startedAt, completedAt: item.completedAt, now: $0)
            }
            if item.open != nil {
                LucideIcon(.chevronRight, size: 14)
                    .foregroundStyle(hovering ? palette.foreground : palette.mutedForeground.opacity(0.6))
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(hovering && item.open != nil ? palette.accentFill.opacity(0.2) : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// A 24pt round avatar with the provider's 14pt logo (or a bot) and, for one subagent, its 8pt status dot.
struct SubagentAvatar: View {
    let provider: Provider?
    let status: SubagentCardStatus?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SubagentAvatar.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Group {
            if let provider {
                ProviderLogoMark(provider: provider)
            } else {
                LucideIcon(.bot, size: 14).foregroundStyle(palette.mutedForeground)
            }
        }
        .frame(width: 14, height: 14)
        .frame(width: 24, height: 24)
        .background(palette.muted, in: Circle())
        .overlay { Circle().strokeBorder(palette.border.opacity(0.7)) }
        .overlay { Circle().inset(by: -2).strokeBorder(palette.canvas, lineWidth: 2) }
        .overlay(alignment: .bottomTrailing) {
            if let status {
                Circle()
                    .fill(SubagentTimeline.dot(status, palette))
                    .frame(width: 8, height: 8)
                    .overlay { Circle().inset(by: -2).strokeBorder(palette.canvas, lineWidth: 2) }
                    .offset(x: 1, y: 1)
            }
        }
        .accessibilityHidden(true)
    }
}

/// AgentElapsed in the timeline (12s, 3m 05s, 1h 02m), ticking while the subagent works.
private struct SubagentElapsedText: View {
    let active: Bool
    let elapsed: (Date) -> TimeInterval?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SubagentElapsedText.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Group {
            if active {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(verbatim: elapsed(context.date).map(ThreadLineage.cardElapsed) ?? "")
                }
            } else if let interval = elapsed(.now) {
                Text(verbatim: ThreadLineage.cardElapsed(interval))
            }
        }
        .t3Font(size: 12)
        .monospacedDigit()
        .foregroundStyle(palette.mutedForeground)
        .fixedSize()
        .accessibilityHidden(true)
    }
}

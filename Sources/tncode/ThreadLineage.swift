import SwiftUI

/// The status a Lineage row shows: T3 Code's agent status labels (formatAgentStatus) and the dot colors of
/// ThreadRelationshipIcon.
enum ThreadLineageStatus: Equatable {
    case starting, queued, running, waiting, done, failed, stopped, idle

    init(_ status: DelegatedTaskStatus) {
        self = switch status {
        case .queued: .queued
        case .starting: .starting
        case .running: .running
        case .waiting: .waiting
        case .completed: .done
        case .failed: .failed
        case .cancelled, .interrupted: .stopped
        }
    }

    init(_ status: ProviderSubagentStatus) {
        self = switch status {
        case .pending: .queued
        case .running: .running
        case .waiting: .waiting
        case .idle: .idle
        case .completed: .done
        case .failed: .failed
        case .cancelled, .interrupted: .stopped
        }
    }

    var label: String {
        switch self {
        case .starting: String(localized: "Starting")
        case .queued: String(localized: "Queued")
        case .running: String(localized: "Running")
        case .waiting: String(localized: "Waiting")
        case .done: String(localized: "Done")
        case .failed: String(localized: "Failed")
        case .stopped: String(localized: "Stopped")
        case .idle: String(localized: "Idle")
        }
    }

    /// T3 Code's isTerminalAgentStatus: settled subagents move to Previous agents.
    var isSettled: Bool {
        switch self {
        case .done, .failed, .stopped, .idle: true
        case .starting, .queued, .running, .waiting: false
        }
    }

    func dot(_ palette: T3Palette) -> Color {
        switch self {
        case .running, .queued, .waiting: palette.info
        case .failed: palette.destructive
        case .done: palette.success
        case .starting, .stopped, .idle: palette.mutedForeground.opacity(0.45)
        }
    }
}

/// The status in a subagent's hover card: T3 Code's subagent statuses, each with the icon and color of its label.
enum SubagentCardStatus: Equatable {
    case idle, pending, running, waiting, completed, failed, cancelled, interrupted

    enum Tone: Equatable { case info, error, success, muted }

    init(_ status: DelegatedTaskStatus) {
        self = switch status {
        case .queued, .starting: .pending
        case .running: .running
        case .waiting: .waiting
        case .completed: .completed
        case .failed: .failed
        case .cancelled: .cancelled
        case .interrupted: .interrupted
        }
    }

    init(_ status: ProviderSubagentStatus) {
        self = switch status {
        case .pending: .pending
        case .running: .running
        case .waiting: .waiting
        case .idle: .idle
        case .completed: .completed
        case .failed: .failed
        case .cancelled: .cancelled
        case .interrupted: .interrupted
        }
    }

    /// T3 Code's isOrchestrationV2WorkActive.
    var isWorking: Bool { self == .pending || self == .running || self == .waiting }

    var label: String {
        switch self {
        case .idle: String(localized: "Idle")
        case .pending: String(localized: "Pending")
        case .running: String(localized: "Running")
        case .waiting: String(localized: "Waiting")
        case .completed: String(localized: "Completed")
        case .failed: String(localized: "Failed")
        case .cancelled: String(localized: "Cancelled")
        case .interrupted: String(localized: "Interrupted")
        }
    }

    var tone: Tone {
        switch self {
        case .pending, .running, .waiting: .info
        case .failed: .error
        case .completed: .success
        case .idle, .cancelled, .interrupted: .muted
        }
    }

    var glyph: LucideGlyph {
        switch tone {
        case .error: .circleX
        case .success: .circleCheck
        case .info, .muted: .circleDashed
        }
    }

    func color(_ palette: T3Palette) -> Color {
        switch tone {
        case .info: palette.info
        case .error: palette.destructive
        case .success: palette.success
        case .muted: palette.mutedForeground
        }
    }
}

/// ThreadRelationshipsPanel's Lineage rows for one thread: the thread it came from, its forks, and the subagents
/// it delegated to, split as T3 Code splits them into related rows, active agents and Previous agents.
struct ThreadLineage {
    enum Kind: Equatable { case parent, parentAgent, delegatedFrom, fork, subagent, remoteSubagent, sideChat }

    struct Row: Identifiable {
        let id: String
        let kind: Kind
        let title: String
        let status: ThreadLineageStatus
        var threadID: UUID?
        var projectID: UUID?
        var task: DelegatedTask?
        /// A provider's own subagent: the record its child thread keeps.
        var native: Conversation.ProviderSubagent?
        /// The linked environment a remote subagent runs on, or the one that delegated this thread.
        var environmentLabel: String?

        var isSubagent: Bool { kind == .subagent || kind == .remoteSubagent }
    }

    /// A workspace row of a subagent's hover card: where the child works, shown only where it differs from the
    /// parent.
    struct WorkspaceRow: Equatable {
        enum Kind: Equatable { case project, branch, worktree, workspace }
        let kind: Kind
        let value: String

        var label: String {
            switch kind {
            case .project: String(localized: "Project")
            case .branch: String(localized: "Branch")
            case .worktree: String(localized: "Worktree")
            case .workspace: String(localized: "Workspace")
            }
        }

        /// A branch shows a branch icon; a project, worktree or folder shows a folder.
        var glyph: LucideGlyph { kind == .branch ? .gitBranch : .folder }
    }

    var related: [Row] = []
    var active: [Row] = []
    var previous: [Row] = []
    /// The thread on a linked environment that delegated this one, shown first in its own list.
    var delegatedFrom: Row?
    /// Subagents running now, including those that have no thread here yet.
    var runningCount = 0

    var isEmpty: Bool {
        related.isEmpty && active.isEmpty && previous.isEmpty && runningCount == 0 && delegatedFrom == nil
    }

    /// The heading stays hidden while the section holds only Previous agents, which carry their own label. A live
    /// agent session shows it for its Disconnect menu.
    func showsHeading(liveSession: Bool = false) -> Bool {
        runningCount > 0 || liveSession || !related.isEmpty || !active.isEmpty || delegatedFrom != nil
    }

    /// T3 Code shows the section for its rows, or, with a live agent session, beside side chats for the Disconnect
    /// menu.
    func renders(liveSession: Bool, sideChats: Int) -> Bool {
        !isEmpty || (liveSession && sideChats > 0)
    }

    /// `environmentLabel` names a linked environment configured here, or nil.
    init(thread: Conversation, project: Project, projects: [Project], parentAgent: (threadID: UUID, projectID: UUID)?,
         subagents: [DelegatedTask], threadStatus: (Conversation) -> ThreadLineageStatus,
         taskStatus: (DelegatedTask) -> DelegatedTaskStatus, environmentLabel: (String) -> String? = { _ in nil }) {
        if let origin = thread.delegatedFrom {
            delegatedFrom = Row(id: "delegated-from:\(origin.environmentID):\(origin.threadID)", kind: .delegatedFrom,
                                title: origin.title, status: .idle, environmentLabel: environmentLabel(origin.environmentID))
        }
        func conversation(_ id: UUID, in projectID: UUID?) -> (Conversation, UUID)? {
            for candidate in projects where projectID == nil || candidate.id == projectID {
                if let found = candidate.conversations.first(where: { $0.id == id }) { return (found, candidate.id) }
            }
            return nil
        }
        if let origin = thread.forkOrigin, let parent = project.conversations.first(where: { $0.id == origin.threadID }) {
            related.append(Row(id: parent.id.uuidString, kind: .parent, title: parent.displayTitle,
                               status: threadStatus(parent), threadID: parent.id, projectID: project.id))
        }
        if let parentAgent, let (parent, projectID) = conversation(parentAgent.threadID, in: parentAgent.projectID) {
            related.append(Row(id: parent.id.uuidString, kind: .parentAgent, title: parent.displayTitle,
                               status: threadStatus(parent), threadID: parent.id, projectID: projectID))
        }
        related += project.conversations.filter { $0.forkOrigin?.threadID == thread.id }.map {
            Row(id: $0.id.uuidString, kind: .fork, title: $0.displayTitle, status: threadStatus($0),
                threadID: $0.id, projectID: project.id)
        }

        var remoteActive: [Row] = [], remotePrevious: [Row] = []
        // The app's delegated tasks and the agent's own subagents, newest first.
        var agents: [(started: Date, row: Row)] = []
        for task in subagents {
            let status = ThreadLineageStatus(taskStatus(task))
            if task.childThreadID == nil, status == .running { runningCount += 1 }
            if task.remoteRequest != nil {
                guard let remote = task.remoteSnapshot?.child else { continue }
                let row = Row(id: task.id.uuidString, kind: .remoteSubagent, title: Self.subagentTitle(task.title),
                              status: status, task: task, environmentLabel: remote.label)
                agents.append((task.createdAt, row))
                continue
            }
            guard let child = task.childThreadID else { continue }
            let found = conversation(child, in: task.projectID)
            agents.append((task.createdAt, Row(id: child.uuidString, kind: .subagent,
                                               title: Self.subagentTitle(found?.0.displayTitle ?? task.title), status: status,
                                               threadID: found == nil ? nil : child, projectID: found?.1, task: task)))
        }
        // The agent's own subagents work in the parent's project and checkout.
        for child in project.conversations {
            guard let native = child.providerSubagent, native.parentThreadID == thread.id, native.nativeID != nil
            else { continue }
            let row = Row(id: child.id.uuidString, kind: .subagent, title: Self.subagentTitle(child.displayTitle),
                          status: ThreadLineageStatus(native.status ?? .interrupted), threadID: child.id,
                          projectID: project.id, native: native)
            agents.append((native.startedAt ?? child.lastActiveAt ?? .distantPast, row))
        }
        for (_, row) in agents.sorted(by: { $0.started > $1.started }) {
            if row.kind == .remoteSubagent {
                if row.status.isSettled { remotePrevious.append(row) } else { remoteActive.append(row) }
            } else if row.status.isSettled {
                previous.append(row)
            } else {
                active.append(row)
                if row.status == .running { runningCount += 1 }
            }
        }
        active += remoteActive
        previous += remotePrevious
    }

    /// T3 Code's formatSubagentTitle: drops a "Subagent:" prefix and names a `/root/…` path by its last part.
    static func subagentTitle(_ title: String) -> String {
        var text = title
        if let prefix = text.range(of: #"^Subagent:\s*"#, options: [.regularExpression, .caseInsensitive]) {
            text.removeSubrange(prefix)
        }
        guard let match = text.wholeMatch(of: #/^/root/(?:[^/]+/)*([^/]+)/?$/#) else { return text }
        let name = String(match.1).replacing(#/[_\s]+/#, with: " ").trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return text }
        return name.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// A remote child's link, given as a URL or as a Markdown link.
    static func remoteURL(_ raw: String) -> URL? {
        if let start = raw.range(of: "]("), raw.hasSuffix(")") {
            return URL(string: String(raw[start.upperBound..<raw.index(before: raw.endIndex)]))
        }
        return URL(string: raw)
    }

    /// AgentElapsed's compact form: seconds, then minutes, then hours with one decimal under ten hours.
    static func compactElapsed(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        if seconds < 60 { return String(localized: "\(seconds)s") }
        let minutes = seconds / 60
        if minutes < 60 { return String(localized: "\(minutes)m") }
        if minutes >= 600 { return String(localized: "\(minutes / 60)h") }
        return String(localized: "\((Double(minutes / 6) / 10).formatted(.number.precision(.fractionLength(0...1))))h")
    }

    /// agentElapsedMs: the time since the subagent started while it works, its run time once it has settled.
    static func elapsed(_ task: DelegatedTask, status: ThreadLineageStatus, now: Date) -> TimeInterval? {
        elapsed(startedAt: task.startedAt, completedAt: task.completedAt, settled: status.isSettled, now: now)
    }

    static func elapsed(startedAt: Date?, completedAt: Date?, settled: Bool, now: Date) -> TimeInterval? {
        guard let startedAt else { return nil }
        if !settled { return now.timeIntervalSince(startedAt) }
        return completedAt.map { $0.timeIntervalSince(startedAt) }
    }

    /// A row's elapsed time: its delegated task's, or its provider subagent's.
    static func elapsed(_ row: Row, now: Date) -> TimeInterval? {
        if let task = row.task { return elapsed(task, status: row.status, now: now) }
        guard let native = row.native else { return nil }
        return elapsed(startedAt: native.startedAt, completedAt: native.completedAt, settled: row.status.isSettled, now: now)
    }

    /// AgentElapsed's full form, in the hover card: 12s, 3m 05s, 1h 02m.
    static func cardElapsed(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        let minutes = seconds / 60
        if minutes == 0 { return String(localized: "\(seconds)s") }
        let hours = minutes / 60
        if hours == 0 { return String(localized: "\(minutes)m \(String(format: "%02d", seconds % 60))s") }
        // Its own key: T3 Code writes this elapsed time without the spaces of the working timer's.
        return String(localized: "\(String(hours))h \(String(format: "%02d", minutes % 60))m")
    }

    static let snippetLimit = 280

    /// The hover card's line of output: a finished subagent's result before its progress, a working one's
    /// progress before its result, with runs of whitespace as one space and cut to 280 characters.
    static func snippet(settled: Bool, result: String?, progress: String?) -> String? {
        let first = settled ? result : progress
        let second = settled ? progress : result
        let text = [first, second].lazy.compactMap { $0.map { String($0.drop(while: \.isWhitespace)) } }
            .first { !$0.isEmpty } ?? ""
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.count > snippetLimit else { return collapsed }
        return String(collapsed.prefix(snippetLimit)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The hover card's workspace rows: the child's project when it is not the parent's, and its branch, worktree
    /// or folder when it works in another checkout than the parent.
    static func workspaceRows(parentProjectID: UUID, parentDirectory: String, childProject: Project?,
                              childDirectory: String?, childBranch: String?, childInWorktree: Bool) -> [WorkspaceRow] {
        var rows: [WorkspaceRow] = []
        if let childProject, childProject.id != parentProjectID {
            rows.append(WorkspaceRow(kind: .project, value: childProject.title))
        }
        if let childDirectory, childDirectory != parentDirectory {
            let kind: WorkspaceRow.Kind = childBranch != nil ? .branch : childInWorktree ? .worktree : .workspace
            rows.append(WorkspaceRow(kind: kind,
                                     value: childBranch ?? URL(fileURLWithPath: childDirectory).lastPathComponent))
        }
        return rows
    }

    /// The provider whose logo stands for a remote child: its driver as the link reported it, else, from a peer
    /// that does not report drivers, its provider instance when that bears a driver's name. Nil keeps the bot.
    static func remoteProvider(driverKind: String?, providerInstanceId: String?) -> Provider? {
        switch driverKind ?? providerInstanceId {
        case "codex": .codex
        case "openai": .openai
        case "claudeAgent", "claude": .claude
        case "anthropic": .anthropic
        case "copilot", "githubCopilot": .copilot
        case "opencode": .opencode
        default: nil
        }
    }
}

/// ThreadRelationshipIcon: a 16pt icon with an 8pt status dot ringed in the card's color at its lower right.
/// Subagents show their provider's logo instead of a glyph.
struct ThreadRelationshipIcon: View {
    enum Mark { case glyph(LucideGlyph), provider(Provider) }

    let mark: Mark
    let status: ThreadLineageStatus
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadRelationshipIcon.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Group {
            switch mark {
            case .glyph(let glyph): LucideIcon(glyph)
            case .provider(let provider): ProviderLogoMark(provider: provider)
            }
        }
        .foregroundStyle(palette.mutedForeground)
        .frame(width: 16, height: 16)
        .overlay(alignment: .bottomTrailing) {
            Circle()
                .fill(status.dot(palette))
                .frame(width: 8, height: 8)
                .overlay { Circle().strokeBorder(palette.popover, lineWidth: 2) }
                .offset(x: 4, y: 4)
        }
        .accessibilityHidden(true)
    }
}

/// renderRelationshipRow's content: the icon, the title in 14pt medium at 85%, an arrow on hover for rows that
/// open a thread, then the elapsed time or the status. Subagent rows show a stop button over the time on hover.
/// A row with a hover card shows it instead of the title and hint tooltip.
struct ThreadLineageRowView: View {
    let row: ThreadLineage.Row
    let mark: ThreadRelationshipIcon.Mark
    let hint: String
    var canOpen = true
    let open: () -> Void
    var stop: (() -> Void)?
    var hoverCard: (() -> AnyView)?
    @State private var hovering = false
    @State private var width: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadLineageRowView.body")
        if let hoverCard {
            // Opens to the left after 200 ms, as SubagentHoverCard's PreviewCard does.
            content.t3HoverCard(placement: T3PopupPlacement(side: .leading), content: hoverCard)
        } else {
            content.help(Text(verbatim: "\(row.title)\n\(hint)"))
        }
    }

    private var content: some View {
        let _ = DiagnosticActivity.shared.count("ThreadLineageRowView.content")
        let palette = T3Palette(colorScheme, t3Themes)
        let stoppable = stop != nil
        return Button(action: open) {
            HStack(spacing: 10) {
                ThreadRelationshipIcon(mark: mark, status: row.status)
                Text(verbatim: row.title)
                    .t3Font(size: 14, weight: .medium)
                    .foregroundStyle(palette.foreground.opacity(0.85))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if row.kind == .delegatedFrom {
                    if let label = row.environmentLabel {
                        // max-w-1/2: the environment's name takes at most half the row.
                        Text("on \(label)")
                            .t3Font(size: 11)
                            .foregroundStyle(palette.mutedForeground)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: width > 0 ? width / 2 : nil, alignment: .trailing)
                            .layoutPriority(1)
                    }
                } else {
                    if !row.isSubagent {
                        LucideIcon(.arrowRight, size: 12)
                            .foregroundStyle(palette.mutedForeground)
                            .opacity(hovering ? 1 : 0)
                    }
                    trailing(palette)
                        .opacity(stoppable && hovering ? 0 : 1)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        }
        .buttonStyle(ThreadDetailsRowStyle())
        .disabled(!canOpen)
        .overlay(alignment: .trailing) {
            if let stop, hovering {
                Button(action: stop) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .frame(width: 9, height: 9)
                }
                .buttonStyle(T3IconButtonStyle(size: 24, foreground: palette.destructiveForeground))
                .padding(.trailing, 4)
                .help("Stop subagent")
                .accessibilityLabel(Text("Stop subagent \(row.title)"))
                .accessibilityIdentifier("details-stop-subagent-\(row.id)")
            }
        }
        .onHover { hovering = $0 }
    }

    @ViewBuilder
    private func trailing(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("ThreadLineageRowView.trailing")
        let failed = row.status == .failed
        HStack(spacing: 4) {
            if row.kind == .remoteSubagent, let label = row.environmentLabel {
                Text("on \(label)").lineLimit(1).truncationMode(.tail)
                Text(verbatim: "·")
            }
            if !failed, ThreadLineage.elapsed(row, now: .now) != nil {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(verbatim: ThreadLineage.elapsed(row, now: context.date).map(ThreadLineage.compactElapsed) ?? "")
                        .monospacedDigit()
                }
            } else {
                Text(verbatim: row.status.label)
            }
        }
        .t3Font(size: 11)
        .foregroundStyle(failed ? palette.destructiveForeground : palette.mutedForeground)
        .fixedSize()
    }
}

/// The fork's parent row as T3 Code's merge split (THREAD_DETAILS_PANEL_SPLIT_*): the row that opens the parent, a
/// hairline, a 32pt ghost button with a 12pt git-merge, then the parent's status. The pair fills on hover and each
/// half adds its own fill. While a merge back is unavailable the button stays hoverable at 64%, as T3 Code's
/// `aria-disabled`, so its tooltip can say why, and clicking it does nothing.
struct ThreadLineageMergeRow: View {
    let row: ThreadLineage.Row
    let hint: String
    let canOpen: Bool
    let canMerge: Bool
    let mergeLabel: String
    let mergeHint: String
    let open: () -> Void
    let merge: () -> Void
    @State private var hoveringGroup = false
    @State private var hoveringPrimary = false
    @State private var hoveringSecondary = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadLineageMergeRow.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let fill = palette.detailsRowFill
        HStack(spacing: 0) {
            Button(action: open) {
                HStack(spacing: 10) {
                    ThreadRelationshipIcon(mark: .glyph(.cornerLeftUp), status: row.status)
                    Text(verbatim: row.title)
                        .t3Font(size: 14, weight: .medium)
                        .foregroundStyle(palette.foreground.opacity(0.85))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    LucideIcon(.arrowRight, size: 12)
                        .foregroundStyle(palette.mutedForeground)
                        .opacity(hoveringGroup ? 1 : 0)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .background(canOpen && hoveringPrimary ? fill : .clear,
                            in: UnevenRoundedRectangle(topLeadingRadius: 8, bottomLeadingRadius: 8))
                .contentShape(Rectangle())
            }
            .buttonStyle(ThreadDetailsPressStyle())
            .disabled(!canOpen)
            .opacity(canOpen ? 1 : 0.64)
            .onHover { hoveringPrimary = $0 }
            .help(Text(verbatim: "\(row.title)\n\(hint)"))
            .accessibilityLabel(Text(verbatim: "\(row.title) \(row.status.label)"))
            Rectangle()
                .fill(hoveringGroup ? palette.border.opacity(0.65) : .clear)
                .frame(width: 1, height: 16)
                .accessibilityHidden(true)
            Button { if canMerge { merge() } } label: {
                LucideIcon(.gitMerge, size: 12)
                    .frame(width: 32)
                    .frame(maxHeight: .infinity)
                    .background(hoveringSecondary ? fill : .clear,
                                in: UnevenRoundedRectangle(bottomTrailingRadius: 8, topTrailingRadius: 8))
                    .contentShape(Rectangle())
                    .opacity(canMerge ? 1 : 0.64)
            }
            .buttonStyle(ThreadDetailsPressStyle())
            .onHover { hoveringSecondary = $0 }
            .help(Text(verbatim: mergeHint))
            .accessibilityLabel(Text(verbatim: mergeLabel))
            .accessibilityIdentifier("details-merge-back")
            Text(verbatim: row.status.label)
                .t3Font(size: 11, weight: .medium)
                .foregroundStyle(palette.mutedForeground)
                .padding(.leading, 4)
                .padding(.trailing, 10)
                .fixedSize()
        }
        .foregroundStyle(palette.detailsRowText)
        .frame(height: 32)
        .background(hoveringGroup ? fill : .clear, in: RoundedRectangle(cornerRadius: 8))
        .onHover { hoveringGroup = $0 }
    }
}

/// SubagentHoverCard: a glass card at most 320pt wide with the subagent's title over its model, its status and
/// elapsed time, where it works when that differs from the parent, and a line of its output. Rows without data
/// are left out.
struct SubagentHoverCard: View {
    let title: String
    /// The provider whose logo leads the model row; nil shows a bot.
    let provider: Provider?
    let model: String?
    let effort: String?
    let status: SubagentCardStatus
    let elapsed: (Date) -> TimeInterval?
    let workspace: [ThreadLineage.WorkspaceRow]
    /// Read on every tick, so a working subagent's progress stays current.
    let snippet: () -> String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SubagentHoverCard.body")
        let palette = T3Palette(colorScheme, t3Themes)
        TimelineView(.periodic(from: .now, by: 1)) { context in
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: title)
                    .t3Font(size: 12, weight: .medium)
                    .foregroundStyle(palette.foreground)
                    .lineLimit(1)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Group {
                            if let provider {
                                ProviderLogoMark(provider: provider).opacity(0.6)
                            } else {
                                LucideIcon(.bot, size: 12)
                            }
                        }
                        .frame(width: 12, height: 12)
                        Text(verbatim: modelText)
                            .foregroundStyle(palette.foreground.opacity(0.75))
                            .lineLimit(1)
                    }
                    HStack(spacing: 16) {
                        HStack(spacing: 4) {
                            LucideIcon(status.glyph, size: 12)
                            Text(verbatim: status.label).fontWeight(.medium)
                        }
                        .foregroundStyle(status.color(palette))
                        Spacer(minLength: 0)
                        if let interval = elapsed(context.date) {
                            Text(verbatim: ThreadLineage.cardElapsed(interval)).monospacedDigit()
                        }
                    }
                    ForEach(workspace, id: \.kind) { row in
                        HStack(spacing: 8) {
                            LucideIcon(row.glyph, size: 12)
                            Text(verbatim: row.value)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .accessibilityLabel(Text(verbatim: "\(row.label): \(row.value)"))
                        }
                    }
                    if let snippet = snippet() {
                        HStack(spacing: 8) {
                            LucideIcon(.terminal, size: 12)
                            Text(verbatim: snippet)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground)
                .padding(.leading, 2)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .frame(maxWidth: 320, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .t3PopupSurface(radius: 6)
    }

    /// T3 Code's model label and effort, or Not reported.
    private var modelText: String {
        guard let model, !model.isEmpty else { return String(localized: "Not reported") }
        return effort.map { "\(model) · \($0)" } ?? model
    }
}

/// ThreadLineageGroup's Previous agents header: a bot, the label, how many failed, the count while collapsed,
/// and a chevron that turns when the group opens.
struct ThreadLineageGroupHeader: View {
    let label: String
    let count: Int
    let failed: Int
    let expanded: Bool
    let toggle: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadLineageGroupHeader.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Button(action: toggle) {
            HStack(spacing: 10) {
                ThreadDetailsIcon(glyph: .bot)
                Text(verbatim: label)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if failed > 0 {
                    Text("\(failed) failed")
                        .t3Font(size: 10)
                        .foregroundStyle(palette.destructiveForeground)
                        .fixedSize()
                }
                if !expanded {
                    Text(verbatim: "\(count)")
                        .t3Font(size: 12)
                        .monospacedDigit()
                        .foregroundStyle(palette.mutedForeground)
                }
                LucideIcon(.chevronDown, size: 16)
                    .foregroundStyle(palette.mutedForeground)
                    .rotationEffect(.degrees(expanded ? 0 : -90))
            }
        }
        .buttonStyle(ThreadDetailsRowStyle())
        .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
    }
}

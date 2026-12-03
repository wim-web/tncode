import SwiftUI

struct DelegatedTaskActivityView: View {
    @ObservedObject var model: WorkspaceModel
    let tasks: [DelegatedTask]
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    LucideIcon(.gitFork, size: 15)
                    VStack(alignment: .leading, spacing: 2) {
                        if tasks.count == 1 {
                            Text("1 subagent").t3Font(size: 12, weight: .semibold)
                        } else {
                            Text("\(tasks.count) subagents").t3Font(size: 12, weight: .semibold)
                        }
                        Text(verbatim: statusSummary)
                            .t3Font(size: 11)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    LucideIcon(expanded ? .chevronUp : .chevronDown, size: 13)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("delegated-task-activity")

            if expanded {
                ForEach(tasks) { task in
                    taskRow(task)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        .padding(.bottom, 12)
    }

    private var statusSummary: String {
        let counts = Dictionary(grouping: tasks, by: model.delegationStatus)
        return [.queued, .starting, .running, .waiting, .completed, .failed, .cancelled, .interrupted]
            .compactMap { (status: DelegatedTaskStatus) in
                counts[status].map { "\(String($0.count)) \(status.title)" }
            }
            .joined(separator: " · ")
    }

    @ViewBuilder
    private func taskRow(_ task: DelegatedTask) -> some View {
        let status = model.delegationStatus(task)
        HStack(spacing: 7) {
            LucideIcon(status.glyph, size: 14)
                .foregroundStyle(status == .failed ? Color.red : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: task.title)
                    .t3Font(size: 12, weight: .medium)
                    .lineLimit(1)
                Text(verbatim: modelLabel(task) + " · " + status.title)
                    .t3Font(size: 11)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            elapsed(task)
            if let child = task.childThreadID {
                Button {
                    model.selectConversation(child, in: task.projectID)
                } label: {
                    LucideIcon(.arrowUpRight, size: 13)
                }
                .buttonStyle(.plain)
                .help("Open subagent thread")
                .accessibilityLabel("Open subagent thread")
            } else if let raw = task.remoteSnapshot?.child?.link, let url = remoteURL(raw) {
                Link(destination: url) {
                    LucideIcon(.externalLink, size: 13)
                }
                .help("Open subagent thread")
                .accessibilityLabel("Open subagent thread")
            }
            if !task.status.isTerminal, task.cancelRequestedAt == nil {
                Button {
                    model.cancelDelegation(task.id)
                } label: {
                    LucideIcon(.circleX, size: 13)
                }
                .buttonStyle(.plain)
                .help("Stop subagent")
                .accessibilityLabel("Stop subagent")
            }
        }
        .padding(.vertical, 3)
        .help(task.summary ?? task.title)
        .accessibilityIdentifier("delegated-task-\(task.id)")
    }

    private func modelLabel(_ task: DelegatedTask) -> String {
        task.remoteSnapshot?.executedModel ?? task.remoteSnapshot?.model ?? task.remoteRequest?.model ?? task.model.displayModel
    }

    @ViewBuilder
    private func elapsed(_ task: DelegatedTask) -> some View {
        if let started = task.startedAt {
            if let ended = task.completedAt {
                duration(ended.timeIntervalSince(started))
            } else {
                TimelineView(.periodic(from: started, by: 1)) { context in
                    duration(context.date.timeIntervalSince(started))
                }
            }
        }
    }

    private func duration(_ elapsed: TimeInterval) -> some View {
        let seconds = max(0, Int(elapsed))
        return Text(verbatim: String(format: "%d:%02d", seconds / 60, seconds % 60))
            .t3Font(size: 11)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    private func remoteURL(_ raw: String) -> URL? {
        if let start = raw.range(of: "]("), raw.hasSuffix(")") {
            return URL(string: String(raw[start.upperBound..<raw.index(before: raw.endIndex)]))
        }
        return URL(string: raw)
    }
}

private extension DelegatedTaskStatus {
    var title: String {
        switch self {
        case .queued: String(localized: "Queued")
        case .starting: String(localized: "Starting")
        case .running: String(localized: "Running")
        case .waiting: String(localized: "Needs input")
        case .completed: String(localized: "Completed")
        case .failed: String(localized: "Failed")
        case .cancelled: String(localized: "Cancelled")
        case .interrupted: String(localized: "Interrupted")
        }
    }

    var glyph: LucideGlyph {
        switch self {
        case .queued, .starting: .clock
        case .running: .circleDot
        case .waiting, .failed: .circleAlert
        case .completed: .circleCheck
        case .cancelled, .interrupted: .circleX
        }
    }
}

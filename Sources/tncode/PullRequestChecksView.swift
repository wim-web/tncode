import SwiftUI

struct PullRequestChecksStatus: View {
    let details: GitHubPullRequestDetails
    @Binding var isPresented: Bool
    let compact: Bool
    let workflowResult: Result<GitHubPullRequestWorkflowRuns, Error>?
    let revealChecks: () -> Void

    private var workflowSignals: [GitHubPullRequestWorkflowRun] {
        guard case .success(let page) = workflowResult else { return [] }
        return page.runs.filter { run in
            (run.phase == .pending || run.phase == .actionRequired) && !details.checks.contains {
                $0.phase == run.phase && $0.actionsJob?.repository == details.reference.repository &&
                    $0.actionsJob?.runID == run.id
            }
        }
    }

    private var phases: [GitHubCheck.Phase] { details.checks.map(\.phase) + workflowSignals.map(\.phase) }

    private var phase: GitHubCheck.Phase {
        GitHubCheck.Phase.allCases.first { phases.contains($0) } ?? .unknown
    }

    private var label: String {
        switch phase {
        case .completed: String(localized: "All checks passed")
        case .unknown where !details.checksAvailable: String(localized: "Checks unavailable")
        case .unknown where details.checks.isEmpty: String(localized: "No checks reported")
        default: phase.countLabel(phases.count(where: { $0 == phase }))
        }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestChecksStatus.body")
        Button { isPresented.toggle() } label: {
            ViewThatFits(in: .horizontal) {
                if !compact {
                    HStack(spacing: 6) {
                        CheckPhaseIcon(phase: phase)
                        Text(verbatim: label).lineLimit(1)
                    }
                    .fixedSize()
                }
                CheckPhaseIcon(phase: phase)
            }
            .t3Font(size: 12)
            .foregroundStyle(.secondary)
            .frame(minWidth: 14, minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open checks summary")
        .accessibilityValue(label)
        .accessibilityIdentifier("pr-checks-summary")
        .help(label)
        .t3Popup(isPresented: $isPresented, placement: .init(align: .end)) {
            VStack(alignment: .leading, spacing: 6) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(details.checks.enumerated()), id: \.offset) { index, check in
                            PullRequestCheckStatusRow(check: check, id: index, compact: true)
                        }
                        ForEach(workflowSignals) { run in
                            PullRequestWorkflowRow(run: run, compact: true)
                        }
                        if phases.isEmpty { Text(verbatim: label).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 245)
                Button("Checks") {
                    isPresented = false
                    revealChecks()
                }
                .buttonStyle(T3SmallButtonStyle(kind: .ghost, height: 24))
            }
            .t3Font(size: 12)
            .padding(8)
            .frame(width: 272)
            .t3PopupSurface()
        }
    }
}

struct PullRequestChecksView: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let refresh: () -> Void
    let canRerun: Bool
    let workflowResult: Result<GitHubPullRequestWorkflowRuns, Error>?
    let retryWorkflow: () -> Void

    @Environment(\.pullRequestPanelActions) private var actions
    @State private var selectedLog: CheckRow?
    @State private var rerunning: Int?
    @State private var rerunError: Error?

    private var groups: [GitHubCheck.Phase: [CheckRow]] {
        Dictionary(grouping: details.checks.enumerated().map { CheckRow(id: $0.offset, check: $0.element) }) {
            $0.check.phase
        }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestChecksView.body")
        VStack(alignment: .leading, spacing: 10) {
            if let selectedLog {
                PullRequestCheckLogView(reader: reader, details: details, check: selectedLog.check) {
                    self.selectedLog = nil
                } refresh: {
                    self.selectedLog = nil
                    refresh()
                }
                .id(selectedLog.id)
            } else {
                HStack {
                    Spacer()
                    Button(action: refresh) { LucideIcon(.refreshCw, size: 14) }
                        .buttonStyle(T3IconButtonStyle(size: 24))
                        .help("Refresh checks")
                        .accessibilityLabel("Refresh checks")
                        .accessibilityIdentifier("pr-checks-refresh")
                        .disabled(rerunning != nil)
                }
                if let rerunError {
                    Text("Couldn’t rerun this job. \(rerunError.localizedDescription)")
                        .t3Font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("pr-check-rerun-error")
                }
                checkGroups
                workflows
            }
        }
    }

    private var checkGroups: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestChecksView.checkGroups")
        return VStack(alignment: .leading, spacing: 2) {
            if details.checks.isEmpty {
                Text(details.checksAvailable ? "No checks reported" : "Checks unavailable")
                    .t3Font(size: 12)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("pr-checks-empty")
            }
            ForEach(GitHubCheck.Phase.allCases, id: \.self) { phase in
                if let rows = groups[phase] {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 0) {
                            PullRequestCheckStatusRow(check: row.check, id: row.id, compact: false)
                            checkActions(row)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func checkActions(_ row: CheckRow) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestChecksView.checkActions")
        let check = row.check
        let canReadLog = check.logJob(in: details.reference) != nil
        let handoff = actions.startThread ?? actions.addToChat
        if canReadLog || (check.phase == .failed && handoff != nil) {
            HStack(spacing: 4) {
                if canReadLog {
                    Button("View log") { selectedLog = row }
                        .accessibilityLabel("View log for \(row.title)")
                        .accessibilityIdentifier("pr-check-log-\(row.id)")
                }
                if check.phase == .failed {
                    if canReadLog && canRerun {
                        Button(rerunning == row.id ? "Rerunning…" : "Rerun job") {
                            guard rerunning == nil else { return }
                            rerunError = nil
                            rerunning = row.id
                            Task { await rerun(check) }
                        }
                        .disabled(rerunning != nil)
                        .accessibilityIdentifier("pr-check-rerun-\(row.id)")
                    }
                    if let handoff {
                        Button(actions.startThread == nil ? "Add failure to chat" : "Fix in thread") {
                            handoff(fixPrompt(for: row))
                        }
                    }
                }
            }
            .buttonStyle(T3SmallButtonStyle(kind: .ghost, height: 22))
            .padding(.leading, 20)
        }
    }

    @ViewBuilder
    private var workflows: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestChecksView.workflows")
        Text("GitHub Actions runs").t3Font(size: 12, weight: .medium).foregroundStyle(.secondary)
            .padding(.top, 4)
        switch workflowResult {
        case nil:
            ProgressView("Loading workflow runs…").controlSize(.small).t3Font(size: 12)
        case .failure(let error):
            HStack {
                Text("Couldn’t load workflow runs. \(error.localizedDescription)")
                    .t3Font(.caption)
                    .foregroundStyle(.secondary)
                Button("Retry", action: retryWorkflow)
            }
        case .success(let page):
            if page.runs.isEmpty {
                Text("No linked workflow runs")
                    .t3Font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(page.runs) { PullRequestWorkflowRow(run: $0, compact: false) }
            if page.isPartial {
                Text("Showing workflow runs from the latest results.")
                    .t3Font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func fixPrompt(for row: CheckRow) -> String {
        let check = row.check
        let request = String(localized: "Investigate and fix the failing check \(row.title) for pull request \(details.url.absoluteString) at commit \(details.headOID).")
        guard let url = check.url else { return request }
        return request + "\n\n" + url.absoluteString
    }

    private func rerun(_ check: GitHubCheck) async {
        do {
            try await reader.rerunCheck(check, in: details)
            try Task.checkCancellation()
            rerunning = nil
            refresh()
        } catch {
            guard !Task.isCancelled else { return }
            rerunError = error
            rerunning = nil
        }
    }

    private struct CheckRow: Identifiable {
        let id: Int
        let check: GitHubCheck

        var title: String {
            guard let workflow = check.workflowName, !workflow.isEmpty else { return check.name }
            return "\(workflow) / \(check.name)"
        }
    }
}

private struct PullRequestWorkflowRow: View {
    let run: GitHubPullRequestWorkflowRun
    let compact: Bool

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestWorkflowRow.body")
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            CheckPhaseIcon(phase: run.phase)
            Link(run.name, destination: run.url).t3Font(.callout)
                .accessibilityIdentifier(compact ? "pr-workflow-summary-run-\(run.id)" : "pr-workflow-run-\(run.id)")
            Spacer(minLength: 4)
            if run.phase == .actionRequired {
                Text("Approval required")
            } else {
                Text(run.status.isEmpty ? String(localized: "Unknown status") : GitHubCheck.statusLabel(run.status))
            }
        }
        .t3Font(.caption)
    }

}

private struct PullRequestCheckStatusRow: View {
    let check: GitHubCheck
    let id: Int
    let compact: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    @State private var hovered = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCheckStatusRow.body")
        Group {
            if let url = check.url {
                Link(destination: url) { row }
                    .buttonStyle(.plain)
                    .help("Open check details")
                    .accessibilityLabel("Open check details for \(check.name)")
                    .accessibilityIdentifier(compact ? "pr-check-summary-open-\(id)" : "pr-check-open-\(id)")
            } else {
                row
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(hovered && check.url != nil ? T3Palette(colorScheme, themes).accentFill : .clear,
                    in: RoundedRectangle(cornerRadius: 6))
        .onHover { hovered = $0 }
    }

    private var row: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCheckStatusRow.row")
        return HStack(alignment: .top, spacing: 8) {
            CheckPhaseIcon(phase: check.phase)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: check.name)
                if let workflow = check.workflowName, !workflow.isEmpty {
                    Text(verbatim: workflow).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: check.statusLabel)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(compact ? "pr-check-summary-status-\(id)" : "pr-check-status-\(id)")
        }
        .t3Font(size: 12)
        .contentShape(Rectangle())
    }
}

private extension GitHubCheck.Phase {
    func countLabel(_ count: Int) -> String {
        switch self {
        case .failed: String(localized: "\(count) failed")
        case .actionRequired: String(localized: "\(count) awaiting action")
        case .pending: String(localized: "\(count) pending")
        case .completed: String(localized: "\(count) completed")
        case .unknown: String(localized: "\(count) with unknown status")
        }
    }
}

private struct CheckPhaseIcon: View {
    let phase: GitHubCheck.Phase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("CheckPhaseIcon.body")
        let palette = T3Palette(colorScheme, themes)
        let appearance: (LucideGlyph, Color) = switch phase {
        case .failed: (.circleX, palette.destructiveForeground)
        case .actionRequired: (.circleAlert, palette.warning)
        case .pending: (.clock, palette.warning)
        case .completed: (.circleCheck, palette.success)
        case .unknown: (.circleDot, palette.mutedForeground)
        }
        LucideIcon(appearance.0, size: 14)
            .foregroundStyle(appearance.1)
            .accessibilityHidden(true)
    }
}

struct PullRequestCheckLogView: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let check: GitHubCheck
    let back: () -> Void
    let refresh: () -> Void
    @State private var retry = 0
    @State private var result: Result<GitHubCheckLog, Error>?

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCheckLogView.body")
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(action: back) { Label("Back to checks", systemImage: "chevron.left") }
                    .accessibilityIdentifier("pr-check-log-back")
                Spacer()
                if let url = check.url {
                    Link(destination: url) { Label("Open check details", systemImage: "arrow.up.right.square") }
                        .accessibilityIdentifier("pr-check-log-open")
                }
            }
            Text(verbatim: check.name)
                .t3Font(.title3, weight: .semibold)
                .accessibilityIdentifier("pr-check-log-title")
            if let workflow = check.workflowName, !workflow.isEmpty {
                Text(verbatim: workflow)
                    .t3Font(.caption)
                    .foregroundStyle(.secondary)
            }
            Divider()
            switch result {
            case nil:
                ProgressView("Loading job log…")
                    .accessibilityIdentifier("pr-check-log-loading")
            case .success(let log):
                if log.truncated {
                    Text("Showing the end of this log.")
                        .t3Font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("pr-check-log-truncated")
                }
                ScrollView {
                    Text(verbatim: log.text)
                        .t3Font(.caption, design: .monospaced)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("pr-check-log-text")
                }
                .frame(maxHeight: 340)
            case .failure(let error):
                Text(error.localizedDescription)
                    .accessibilityIdentifier("pr-check-log-error")
                switch error as? GitHubCheckLogError {
                case .unsupported:
                    EmptyView()
                case .checkChanged:
                    Button("Refresh pull request", action: refresh)
                        .accessibilityIdentifier("pr-check-log-refresh")
                default:
                    Button("Retry") { retry += 1 }
                        .accessibilityIdentifier("pr-check-log-retry")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: retry) { await load() }
    }

    @MainActor
    private func load() async {
        guard !Task.isCancelled else { return }
        result = nil
        do {
            let log = try await reader.checkLog(for: check, in: details)
            guard !Task.isCancelled else { return }
            result = .success(log)
        } catch {
            guard !Task.isCancelled else { return }
            result = .failure(error)
        }
    }
}

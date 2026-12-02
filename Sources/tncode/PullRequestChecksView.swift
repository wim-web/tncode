import SwiftUI

struct PullRequestChecksView: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let refresh: () -> Void

    @Environment(\.pullRequestPanelActions) private var actions
    @State private var showPopover = false
    @State private var showCompleted = false
    @State private var selectedLog: CheckRow?
    @State private var rerunning: Int?
    @State private var rerunError: Error?
    @State private var workflowResult: Result<GitHubPullRequestWorkflowRuns, Error>?
    @State private var workflowRetry = 0

    private var groups: [GitHubCheck.Phase: [CheckRow]] {
        Dictionary(grouping: details.checks.enumerated().map { CheckRow(id: $0.offset, check: $0.element) }) {
            $0.check.phase
        }
    }

    private var workflowSignals: [GitHubPullRequestWorkflowRun] {
        guard case .success(let page) = workflowResult else { return [] }
        let signals = page.runs.filter { $0.phase == .pending || $0.phase == .actionRequired }
        return signals.filter { run in
            !details.checks.contains { check in
                check.phase == run.phase && check.actionsJob?.repository == details.reference.repository &&
                    check.actionsJob?.runID == run.id
            }
        }
    }

    var body: some View {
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
                    Text("Checks").t3Font(.headline)
                    if !details.checks.isEmpty || !workflowSignals.isEmpty { summaryButton }
                    Spacer()
                    Button(action: refresh) { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(T3SmallButtonStyle(kind: .ghost))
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
                checkGroups(compact: false)
                workflows
            }
        }
        .task(id: workflowRetry) { await loadWorkflows() }
    }

    private var summaryButton: some View {
        let groups = self.groups
        let signals = Dictionary(grouping: workflowSignals, by: \.phase)
        let phase = GitHubCheck.Phase.allCases.first { groups[$0] != nil || signals[$0] != nil } ?? .unknown
        let count = (groups[phase]?.count ?? 0) + (signals[phase]?.count ?? 0)
        return Button {
            showCompleted = false
            showPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                CheckPhaseIcon(phase: phase)
                Text(phase.countLabel(count))
            }
        }
        .buttonStyle(T3SmallButtonStyle())
        .accessibilityLabel("Open checks summary")
        .accessibilityValue(phase.countLabel(count))
        .accessibilityIdentifier("pr-checks-summary")
        .t3Popup(isPresented: $showPopover, placement: T3PopupPlacement(align: .start)) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !details.checks.isEmpty { checkGroups(compact: true) }
                    ForEach(workflowSignals) { workflowRow($0, compact: true) }
                }
                .padding(12)
            }
            .frame(width: 330)
            .frame(maxHeight: 310)
            .t3PopupSurface()
        }
    }

    private func checkGroups(compact: Bool) -> some View {
        let groups = self.groups
        let canCollapse = compact && groups[.completed] != nil && (groups.count > 1 || !workflowSignals.isEmpty)
        return VStack(alignment: .leading, spacing: 10) {
            if details.checks.isEmpty {
                Text("No checks reported")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("pr-checks-empty")
            }
            ForEach(GitHubCheck.Phase.allCases, id: \.self) { phase in
                if let rows = groups[phase], phase != .completed || showCompleted || !canCollapse {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(phase.countLabel(rows.count))
                            .t3Font(.caption, weight: .semibold)
                            .foregroundStyle(.secondary)
                        ForEach(rows) { row in
                            checkRow(row, compact: compact)
                        }
                    }
                }
            }
            if canCollapse {
                Button(showCompleted ? "Hide completed checks" : "Show completed checks") { showCompleted.toggle() }
                    .buttonStyle(T3SmallButtonStyle(kind: .ghost))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func checkRow(_ row: CheckRow, compact: Bool) -> some View {
        let check = row.check
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                CheckPhaseIcon(phase: check.phase)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: check.name).t3Font(.callout)
                    if let workflow = check.workflowName, !workflow.isEmpty {
                        Text(verbatim: workflow).t3Font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 4)
                Text(verbatim: check.statusLabel)
                    .t3Font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(compact ? "pr-check-summary-status-\(row.id)" : "pr-check-status-\(row.id)")
                if let url = check.url {
                    Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                        .help("Open check details")
                        .accessibilityLabel("Open check details for \(check.name)")
                        .accessibilityIdentifier(compact ? "pr-check-summary-open-\(row.id)" : "pr-check-open-\(row.id)")
                }
            }
            if !compact { checkActions(row) }
        }
    }

    @ViewBuilder
    private func checkActions(_ row: CheckRow) -> some View {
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
                    if canReadLog {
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
        Text("GitHub Actions runs").t3Font(.headline)
            .padding(.top, 4)
        switch workflowResult {
        case nil:
            ProgressView("Loading workflow runs…")
        case .failure(let error):
            HStack {
                Text("Couldn’t load workflow runs. \(error.localizedDescription)")
                    .t3Font(.caption)
                    .foregroundStyle(.secondary)
                Button("Retry") { workflowRetry += 1 }
            }
        case .success(let page):
            if page.runs.isEmpty {
                Text("No linked workflow runs")
                    .t3Font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(page.runs) { workflowRow($0, compact: false) }
            if page.isPartial {
                Text("Showing workflow runs from the latest results.")
                    .t3Font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func workflowRow(_ run: GitHubPullRequestWorkflowRun, compact: Bool) -> some View {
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

    private func fixPrompt(for row: CheckRow) -> String {
        let check = row.check
        let request = String(localized: "Investigate and fix the failing check \(row.title) for pull request \(details.url.absoluteString) at commit \(details.headOID).")
        guard let url = check.url else { return request }
        return request + "\n\n" + url.absoluteString
    }

    private func loadWorkflows() async {
        workflowResult = nil
        do {
            let page = try await reader.workflowRuns(in: details)
            try Task.checkCancellation()
            workflowResult = .success(page)
        } catch {
            guard !Task.isCancelled else { return }
            workflowResult = .failure(error)
        }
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

    private var style: (icon: String, color: Color) {
        switch phase {
        case .failed: ("xmark.circle", .red)
        case .actionRequired: ("exclamationmark.circle", .orange)
        case .pending: ("clock", .orange)
        case .completed: ("checkmark.circle", .green)
        case .unknown: ("questionmark.circle", .secondary)
        }
    }

    var body: some View {
        Image(systemName: style.icon)
            .foregroundStyle(style.color)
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

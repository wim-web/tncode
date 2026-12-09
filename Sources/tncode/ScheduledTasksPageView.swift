import SwiftUI

/// A page the sidebar opens over the open thread: GitHub's lists, or the scheduled tasks and one task's page.
enum WorkspaceUtilityPage: Hashable {
    case gitHub(GitHubUtilityPage)
    /// The list of tasks, or the page of the task with this id.
    case scheduledTasks(task: UUID? = nil)

    var isScheduledTasks: Bool {
        if case .scheduledTasks = self { return true }
        return false
    }
}

/// The Scheduled tasks page the sidebar's timer opens: every task with its schedule and a switch, and behind each
/// row the task's own page with its settings, model, prompt and run history.
struct ScheduledTasksPageView: View {
    @ObservedObject var workspace: WorkspaceModel
    /// The task whose page is open; nil shows the list.
    @Binding var selection: UUID?
    /// The project a new task starts in.
    let preferredProject: UUID?
    var leadingInset: CGFloat = 20
    /// Opens a run's thread, by project and thread id, and leaves the page.
    let openThread: (UUID, UUID) -> Void
    @State private var editor: AutomationTask?
    @State private var deleteTarget: AutomationTask?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private var selected: AutomationTask? {
        selection.flatMap { id in workspace.automationTasks.first { $0.id == id } }
    }

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let task = selected
        VStack(spacing: 0) {
            header(task, palette)
            ScrollView {
                SettingsColumnLayout(spacing: 28) {
                    if let task {
                        ScheduledTaskDetail(workspace: workspace, task: task, openThread: openThread,
                                            save: { updated in perform { try workspace.saveAutomation(updated) } },
                                            delete: { deleteTarget = task })
                    } else {
                        list(palette)
                    }
                }
                .frame(maxWidth: 800, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 4)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(task?.id)
        }
        .foregroundStyle(palette.foreground)
        .background(palette.canvas)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("scheduled-tasks-page")
        .sheet(item: $editor) { task in
            AutomationEditor(model: workspace, task: task,
                             isNew: !workspace.automationTasks.contains { $0.id == task.id })
        }
        .confirmationDialog("Delete this scheduled task?", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        ), presenting: deleteTarget) { task in
            Button("Delete", role: .destructive) {
                perform { try workspace.deleteAutomation(task.id) }
                if selection == task.id { selection = nil }
            }
        } message: { task in
            Text(verbatim: task.title)
        }
    }

    // MARK: Header

    /// The page's title with New task, or on a task's page the way back to the list, the task's name, and its
    /// edit, run now and pause controls in the Automations row's order.
    private func header(_ task: AutomationTask?, _ palette: T3Palette) -> some View {
        HStack(spacing: 12) {
            if let task {
                Button { selection = nil } label: { Text("Scheduled tasks").lineLimit(1) }
                    .buttonStyle(T3TextLinkStyle(color: palette.mutedForeground))
                    .fixedSize(horizontal: true, vertical: false)
                    .accessibilityIdentifier("scheduled-tasks-back")
                Text(verbatim: "/")
                    .fontWeight(.regular)
                    .foregroundStyle(palette.sidebarIcon)
                    .accessibilityHidden(true)
                Text(verbatim: task.title)
                    .lineLimit(1)
                    .help(task.title)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("scheduled-task-title")
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    Button { editor = task } label: { LucideIcon(.pencil, size: 14) }
                        .buttonStyle(T3IconButtonStyle())
                        .help(Text("Edit task"))
                        .accessibilityLabel(Text("Edit \(task.title)"))
                        .accessibilityIdentifier("scheduled-task-edit")
                    if !task.trigger.isGitHub {
                        Button { perform { try workspace.runAutomationNow(task.id) } } label: {
                            LucideIcon(.play, size: 14)
                        }
                        .buttonStyle(T3IconButtonStyle())
                        .disabled(workspace.workspace.automationRunStatus(of: task) == .running)
                        .help(Text("Run now"))
                        .accessibilityLabel(Text("Run \(task.title) now"))
                        .accessibilityIdentifier("scheduled-task-run")
                    }
                    enabledSwitch(task, id: "scheduled-task-enabled").padding(.leading, 4)
                }
            } else {
                Text("Scheduled tasks")
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button("New task", systemImage: "plus") { newTask() }
                    .buttonStyle(T3SmallButtonStyle())
                    .disabled(workspace.projects.isEmpty)
                    .accessibilityIdentifier("scheduled-tasks-new")
            }
        }
        .t3Font(size: 14, weight: .medium)
        .padding(.leading, leadingInset)
        .padding(.trailing, 20)
        .frame(height: WorkspaceLayout.headerHeight)
        .background { WindowDragArea() }
    }

    private func enabledSwitch(_ task: AutomationTask, id: String) -> some View {
        Toggle("", isOn: Binding(get: { task.enabled }, set: { enabled in
            perform { try workspace.setAutomationEnabled(task.id, enabled: enabled) }
        }))
        .toggleStyle(T3SwitchStyle())
        .accessibilityLabel(task.enabled ? Text("Pause \(task.title)") : Text("Resume \(task.title)"))
        .accessibilityIdentifier(id)
    }

    // MARK: List

    @ViewBuilder
    private func list(_ palette: T3Palette) -> some View {
        let tasks = workspace.automationTasks
        if tasks.isEmpty {
            SettingsSection {
                SettingsRow("No scheduled tasks", description: "Tasks run while tncode is open.") { EmptyView() }
            }
        } else {
            SettingsColumnLayout(spacing: 8) {
                SettingsSection {
                    SettingsColumnLayout(spacing: 0) {
                        ForEach(tasks) { task in
                            if task.id != tasks.first?.id { SettingsDivider() }
                            ScheduledTaskListRow(
                                task: task, status: workspace.workspace.automationRunStatus(of: task),
                                project: workspace.projects.count > 1
                                    ? workspace.projects.first { $0.id == task.projectID }?.displayTitle : nil,
                                failure: workspace.automationErrors[task.id],
                                open: { selection = task.id }
                            ) {
                                enabledSwitch(task, id: "scheduled-task-enabled-\(task.id)")
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                }
                SettingsMessage(String(localized: "Tasks run while tncode is open."), isError: false)
                    .padding(.horizontal, 16)
            }
        }
    }

    private func newTask() {
        guard let project = workspace.projects.first(where: { $0.id == preferredProject }) ?? workspace.projects.first else {
            return
        }
        editor = AutomationTask(projectID: project.id, prompt: "",
                                trigger: .fixedTime(hour: 9, minute: 0, weekdays: [],
                                                    timeZone: TimeZone.current.identifier))
    }

    /// A switch, Run now, a model pick or Delete; a failure shows T3 Code's toast.
    private func perform(_ action: () throws -> Void) {
        do {
            try action()
        } catch {
            workspace.toasts.error(String(localized: "Could not update scheduled task"), error)
        }
    }
}

/// One task in the list, shaped like the thread details' Automations row: a calendar clock with the last run's
/// status dot, the task's name over its schedule and next run, then the switch that pauses it. A click on the row
/// opens the task's page.
private struct ScheduledTaskListRow<Control: View>: View {
    let task: AutomationTask
    let status: AutomationRunStatus
    /// The task's project, named when the workspace has more than one.
    let project: String?
    let failure: String?
    let open: () -> Void
    @ViewBuilder let control: Control
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 12) {
            Button(action: open) {
                HStack(spacing: 10) {
                    LucideIcon(.calendarClock)
                        .foregroundStyle(palette.mutedForeground)
                        .frame(width: 16, height: 16)
                        .overlay(alignment: .topTrailing) {
                            Circle().fill(status.dotColor(palette)).frame(width: 6, height: 6).offset(x: 4, y: -4)
                        }
                        .accessibilityHidden(true)
                    // The next run's distance stays current while the page is open.
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: task.title)
                                .t3Font(size: 14, weight: .medium)
                                .foregroundStyle(palette.foreground)
                            Text(verbatim: ([project].compactMap { $0 } + [task.subtitle(now: context.date)])
                                .joined(separator: " · "))
                                .t3Font(size: 12)
                                .foregroundStyle(palette.mutedForeground)
                            if let failure {
                                Text(verbatim: failure)
                                    .t3Font(size: 12)
                                    .foregroundStyle(palette.destructiveForeground)
                            }
                        }
                        .lineLimit(1)
                        .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("scheduled-task-row-\(task.id)")
            control
        }
        .padding(.trailing, 16)
        .background(hovering ? palette.accentFill : .clear)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .contain)
    }
}

/// A task's page: what starts it and where it posts, the model its runs use, its prompt, the runs so far and
/// Delete.
private struct ScheduledTaskDetail: View {
    @ObservedObject var workspace: WorkspaceModel
    let task: AutomationTask
    let openThread: (UUID, UUID) -> Void
    let save: (AutomationTask) -> Void
    let delete: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let project = workspace.projects.first { $0.id == task.projectID }
        let bound = task.boundThreadID.flatMap { id in project?.conversations.first { $0.id == id } }
        SettingsSection {
            fact("Trigger") { Text(verbatim: task.trigger.summary(nextRunAt: task.nextRunAt)) }
            SettingsDivider()
            fact("Next run") { Text(verbatim: nextRun) }
            SettingsDivider()
            fact("Project") {
                HStack(spacing: 6) {
                    if let project {
                        ProjectIconView(icon: project.icon, size: 14, fallback: "bubble.left",
                                        projectName: project.isScratch ? nil : project.title)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: project?.displayTitle ?? String(localized: "Project unavailable"))
                }
            }
            SettingsDivider()
            fact("Destination") { Text(verbatim: task.destination.title) }
            if let project, let bound {
                SettingsDivider()
                fact("Thread") {
                    Button { openThread(project.id, bound.id) } label: { Text(verbatim: bound.displayTitle) }
                        .buttonStyle(T3TextLinkStyle(color: palette.mutedForeground, underline: true))
                        .disabled(bound.archived)
                        .accessibilityIdentifier("scheduled-task-thread")
                }
            }
            SettingsDivider()
            AutomationModelRow(model: workspace, task: task) { selection in
                var updated = task
                updated.modelSelection = selection
                save(updated)
            }
        }
        SettingsSection("Prompt") { prompt(task.prompt, palette) }
        if let fix = task.fixPrompt {
            SettingsSection("Fix prompt after approval") { prompt(fix, palette) }
        }
        SettingsSection("Run history") {
            let runs = task.runs ?? []
            if runs.isEmpty {
                Text("No runs yet")
                    .t3Font(size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                SettingsColumnLayout(spacing: 0) {
                    ForEach(runs) { run in
                        if run.id != runs.first?.id { SettingsDivider() }
                        ScheduledTaskRunRow(run: run, thread: thread(of: run), open: openThread)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 11))
            }
        }
        Button("Delete scheduled task", action: delete)
            .buttonStyle(T3SmallButtonStyle(kind: .destructiveOutline))
            .padding(.horizontal, 16)
            .accessibilityIdentifier("scheduled-task-delete")
    }

    private var nextRun: String {
        if !task.enabled { return String(localized: "Paused") }
        guard let next = task.nextRunAt else { return String(localized: "No upcoming run") }
        return next.formatted(date: .abbreviated, time: .shortened)
    }

    /// The thread a run posted into, with its project, while it exists.
    private func thread(of run: AutomationRunRecord) -> (project: UUID, thread: Conversation)? {
        guard let index = workspace.workspace.threadIndex(of: run.threadID) else { return nil }
        let project = workspace.workspace.projects[index.project]
        return (project.id, project.conversations[index.thread])
    }

    /// A name on the left and its value on the right, in the settings rows' type.
    private func fact<Value: View>(_ title: LocalizedStringKey, @ViewBuilder value: () -> Value) -> some View {
        let palette = T3Palette(colorScheme, t3Themes)
        return HStack(spacing: 24) {
            Text(title)
                .t3Font(size: 14, weight: .medium)
                .foregroundStyle(palette.foreground)
                .fixedSize()
            Spacer(minLength: 0)
            value()
                .t3Font(size: 14)
                .foregroundStyle(palette.mutedForeground)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func prompt(_ text: String, _ palette: T3Palette) -> some View {
        Text(verbatim: text)
            .t3Font(size: 14)
            .lineSpacing(T3Type.bodyLineSpacing)
            .foregroundStyle(palette.foreground)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
    }
}

/// One run in a task's history: how it went, when it started and the thread it posted into, which a click opens.
private struct ScheduledTaskRunRow: View {
    let run: AutomationRunRecord
    let thread: (project: UUID, thread: Conversation)?
    let open: (UUID, UUID) -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    /// An archived thread opens from the archive, not from here.
    private var target: (project: UUID, thread: UUID)? {
        guard let thread, !thread.thread.archived else { return nil }
        return (thread.project, thread.thread.id)
    }

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let color = run.status.dotColor(palette)
        Button { if let target { open(target.project, target.thread) } } label: {
            HStack(spacing: 10) {
                LucideIcon(glyph).foregroundStyle(color).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: run.startedAt.formatted(date: .abbreviated, time: .shortened))
                        .t3Font(size: 14, weight: .medium)
                        .foregroundStyle(palette.foreground)
                    Text(verbatim: run.failure ?? thread?.thread.displayTitle ?? String(localized: "Thread deleted"))
                        .t3Font(size: 12)
                        .foregroundStyle(run.failure == nil ? palette.mutedForeground : palette.destructiveForeground)
                }
                .lineLimit(1)
                .truncationMode(.tail)
                Spacer(minLength: 0)
                Text(verbatim: label).t3Font(size: 12, weight: .medium).foregroundStyle(color).fixedSize()
                LucideIcon(.chevronRight, size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .opacity(target == nil ? 0 : 1)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(target == nil)
        .background(hovering && target != nil ? palette.accentFill : .clear)
        .onHover { hovering = $0 }
        .help(target == nil ? Text(verbatim: "") : Text("Open thread"))
        .accessibilityIdentifier("scheduled-task-run-\(run.id)")
    }

    private var glyph: LucideGlyph {
        switch run.status {
        case .succeeded: .circleCheck
        case .failed: .circleAlert
        case .running, .never: .circleDashed
        }
    }

    private var label: String {
        switch run.status {
        case .succeeded: String(localized: "Done")
        case .failed: String(localized: "Failed")
        case .running, .never: String(localized: "Running")
        }
    }
}

/// The model and effort a task's runs use, as the row Settings › Threads has for a project's model. Until one is
/// picked it shows the project's; the reset goes back to following it.
struct AutomationModelRow: View {
    @ObservedObject var model: WorkspaceModel
    let task: AutomationTask
    /// Nil follows the project again.
    let choose: (ModelSettings?) -> Void

    var body: some View {
        SettingsRow("Model", description: description,
                    reset: task.modelSelection == nil ? nil :
                        SettingsResetButton("Reset to default", id: "reset-scheduled-task-model") { choose(nil) }) {
            AutomationModelControls(model: model, task: task, choose: choose)
        }
    }

    private var description: String {
        let bound = task.boundThreadID != nil
        if task.modelSelection == nil { return String(localized: "Follows the project’s model.") }
        return bound ? String(localized: "Each run moves the thread to this model.")
                     : String(localized: "Each run starts on this model.")
    }
}

/// The composer's model picker and the effort menu for a task. A pick keeps the effort and options chosen so far,
/// as the default model's row does.
struct AutomationModelControls: View {
    @ObservedObject var model: WorkspaceModel
    let task: AutomationTask
    let choose: (ModelSettings?) -> Void

    private var current: ModelSettings {
        task.modelSelection.map(model.selectableModel) ?? model.automationDefaultModel(for: task)
    }

    var body: some View {
        let current = current
        let effort = model.effort(for: current)
        SettingsModelPickerButton(model: model, title: "Model", current: current, choose: { option in
            var next = option.settings
            if next.provider != .local {
                next.thinkingLevel = current.thinkingLevel
                next.options = current.options
            }
            choose(next)
        }, chooseLevel: { level in chooseLevel(level, effort: effort, current: current) },
           chooseOption: { choose($0) })
            .accessibilityIdentifier("scheduled-task-model")
        if effort.isChoosable {
            ThinkingLevelPicker(effort: effort) { level in chooseLevel(level, effort: effort, current: current) }
        }
    }

    private func chooseLevel(_ level: ModelSettings.ThinkingLevel, effort: ModelEffort, current: ModelSettings) {
        guard level != effort.selected else { return }
        var next = current
        next.thinkingLevel = level
        choose(next)
    }
}

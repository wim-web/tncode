import SwiftUI

struct AutomationSettingsView: View {
    @ObservedObject var model: WorkspaceModel
    let preferredProject: UUID?
    /// A task to open in the editor as the page appears: the thread details' pencil and Open automation.
    var editing: UUID?
    @Environment(\.closeSettings) private var closeSettings
    @State private var editor: AutomationTask?
    @State private var deleteTarget: AutomationTask?

    var body: some View {
        let _ = DiagnosticActivity.shared.count("AutomationSettingsView.body")
        SettingsSection("Scheduled tasks", plain: true) {
            if model.automationTasks.isEmpty {
                SettingsRow("No scheduled tasks", description: "Tasks run while tncode is open.") { EmptyView() }
            } else {
                SettingsSection {
                    ForEach(model.automationTasks) { task in
                        if task.id != model.automationTasks.first?.id { SettingsDivider() }
                        taskRow(task)
                    }
                }
                SettingsMessage(String(localized: "Tasks run while tncode is open."), isError: false)
                    .padding(.horizontal, 16)
            }
        } trailing: {
            Button("New task", systemImage: "plus") { newTask() }
                .disabled(model.projects.isEmpty)
        }
        .task(id: editing) {
            if let editing, let task = model.automationTasks.first(where: { $0.id == editing }) { editor = task }
        }
        .sheet(item: $editor) { task in
            AutomationEditor(model: model, task: task, isNew: !model.automationTasks.contains { $0.id == task.id })
        }
        .confirmationDialog("Delete this scheduled task?", isPresented: Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        ), presenting: deleteTarget) { task in
            Button("Delete", role: .destructive) { perform { try model.deleteAutomation(task.id) } }
        } message: { task in
            Text(verbatim: task.title)
        }
    }

    private func taskRow(_ task: AutomationTask) -> some View {
        let _ = DiagnosticActivity.shared.count("AutomationSettingsView.taskRow")
        let project = model.projects.first { $0.id == task.projectID }
        return SettingsRow(task.title, description: task.prompt) {
            HStack(spacing: 12) {
                SettingsSwitch("Enable scheduled task", isOn: Binding(get: { task.enabled }, set: { enabled in
                    var updated = task
                    updated.enabled = enabled
                    perform { try model.saveAutomation(updated) }
                }))
                T3MenuButton(placement: T3PopupPlacement(align: .end), items: {
                    var items: [T3MenuItem] = [.item("Edit task") { editor = task }]
                    if !task.trigger.isGitHub {
                        items.append(.item("Run now") { perform { try model.runAutomationNow(task.id) } })
                    }
                    if let id = task.lastThreadID, project?.conversations.contains(where: { $0.id == id && !$0.archived }) == true {
                        items.append(.item("Open latest run") {
                            model.selectConversation(id, in: task.projectID)
                            if model.conversation?.id == id { closeSettings() }
                        })
                    }
                    return items + [.separator, .item("Delete", destructive: true) { deleteTarget = task }]
                }) { _ in
                    Image(systemName: "ellipsis")
                }
                .buttonStyle(T3IconButtonStyle(size: 24))
                .accessibilityLabel("Scheduled task actions")
            }
        } detail: {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: [project?.displayTitle ?? String(localized: "Project unavailable"),
                                timing(task)].joined(separator: " · "))
                    .t3Font(.caption)
                    .foregroundStyle(.secondary)
                if let run = model.workspace.latestAutomationRun(of: task) {
                    Text(verbatim: run.statusTitle).t3Font(.caption).foregroundStyle(.secondary)
                    if let failure = run.failure { SettingsMessage(failure) }
                }
                if let message = model.automationErrors[task.id] { SettingsMessage(message) }
            }
        }
    }

    private func timing(_ task: AutomationTask) -> String {
        if !task.enabled { return String(localized: "Paused") }
        if let next = task.nextRunAt {
            return String(localized: "Next run: \(next.formatted(date: .abbreviated, time: .shortened))")
        }
        if case let .github(kind, label) = task.trigger {
            return label.isEmpty ? kind.title : kind.title + " · " + label
        }
        return String(localized: "No upcoming run")
    }

    private func newTask() {
        guard let project = model.projects.first(where: { $0.id == preferredProject }) ?? model.projects.first else { return }
        editor = AutomationTask(projectID: project.id, prompt: "",
                                trigger: .fixedTime(hour: 9, minute: 0, weekdays: [], timeZone: TimeZone.current.identifier))
    }

    /// A task's switch, Run now or Delete; a failure shows T3 Code's toast.
    private func perform(_ action: () throws -> Void) {
        do {
            try action()
        } catch {
            model.toasts.error(String(localized: "Could not update scheduled task"), error)
        }
    }
}

private struct AutomationEditor: View {
    enum Kind: String, Identifiable, CaseIterable {
        case fixedTime, once, interval, issue, pullRequest

        var id: Self { self }
        var title: String {
            switch self {
            case .fixedTime: String(localized: "Fixed time")
            case .once: String(localized: "Once")
            case .interval: String(localized: "Interval")
            case .issue: AutomationGitHubKind.issue.title
            case .pullRequest: AutomationGitHubKind.pullRequest.title
            }
        }
        var isGitHub: Bool { self == .issue || self == .pullRequest }
    }

    @ObservedObject var model: WorkspaceModel
    let isNew: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var task: AutomationTask
    @State private var kind: Kind
    @State private var date: Date
    @State private var time: Date
    @State private var weekdays: Set<Int> = []
    @State private var timeZone: TimeZone = .current
    @State private var interval: Double = 3600
    @State private var label = ""
    @State private var fixPrompt: String
    @State private var error: String?

    init(model: WorkspaceModel, task: AutomationTask, isNew: Bool) {
        self.model = model
        self.isNew = isNew
        _task = State(initialValue: task)
        _fixPrompt = State(initialValue: task.fixPrompt ?? "")
        let tomorrow = Date().addingTimeInterval(86_400)
        _date = State(initialValue: tomorrow)
        _time = State(initialValue: Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow)
        switch task.trigger {
        case .once(let time):
            _kind = State(initialValue: .once)
            _date = State(initialValue: time)
        case let .fixedTime(hour, minute, weekdays, zone):
            _kind = State(initialValue: .fixedTime)
            var calendar = Calendar.current
            calendar.timeZone = TimeZone(identifier: zone) ?? .current
            _timeZone = State(initialValue: calendar.timeZone)
            _weekdays = State(initialValue: weekdays)
            _time = State(initialValue: calendar.date(bySettingHour: hour, minute: minute, second: 0, of: tomorrow) ?? tomorrow)
        case .interval(let seconds):
            _kind = State(initialValue: .interval)
            _interval = State(initialValue: seconds)
        case let .github(event, label):
            _kind = State(initialValue: event == .issue ? .issue : .pullRequest)
            _label = State(initialValue: label)
        }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("AutomationEditor.body")
        VStack(alignment: .leading, spacing: 16) {
            Text(isNew ? "New task" : "Edit task").t3Font(.title3, weight: .semibold)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("Task name", text: $task.title)
                        .textFieldStyle(T3TextFieldStyle())
                    if !kind.isGitHub {
                        AutomationDestinationField(threads: model.workspace.automationThreadChoices(in: task.projectID),
                                                   mode: destinationMode, bound: boundThread, choose: bind)
                    }
                    LabeledContent("Project") {
                        T3Select("Project", selection: $task.projectID, options: projectOptions, verbatim: true)
                    }
                    LabeledContent("Trigger") {
                        T3Select("Trigger", selection: $kind, options: Kind.allCases.map { ($0, $0.title) }, verbatim: true)
                    }
                    triggerFields
                    promptEditor("Prompt", text: $task.prompt)
                    promptEditor("Fix prompt after approval (optional)", text: $fixPrompt)
                    LabeledContent("Enable scheduled task") {
                        SettingsSwitch("Enable scheduled task", isOn: $task.enabled)
                    }
                }
            }
            if let error { SettingsMessage(error) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Create task" : "Save task") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(task.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .t3Font(.callout)
        .padding(20)
        .frame(width: 540, height: 600)
        .t3PopupHost()
        .onChange(of: task.projectID) { _, project in
            // A thread from another project no longer fits (T3 Code's project change unbinds it).
            if let bound = task.threadID,
               !model.workspace.automationThreadChoices(in: project).contains(where: { $0.id == bound }) {
                task.threadID = nil
            }
        }
    }

    private var boundThread: Conversation? {
        task.boundThreadID.flatMap { model.workspace.threadIndex(of: $0) }
            .map { model.workspace.projects[$0.project].conversations[$0.thread] }
    }

    /// The Destination select. A new thread each run lets go of the bound thread.
    private var destinationMode: Binding<AutomationThreadMode> {
        Binding(get: { task.destination }, set: { mode in
            if mode == .newThread { task.threadID = nil }
            task.threadMode = mode == .newThread ? nil : mode
        })
    }

    /// The destination combobox: a thread binds the task there, in that thread's project; New thread each run unbinds.
    private func bind(_ thread: Conversation?) {
        guard let thread else {
            task.threadID = nil
            task.threadMode = nil
            return
        }
        if let project = model.projects.first(where: { $0.conversations.contains { $0.id == thread.id } }) {
            task.projectID = project.id
        }
        task.threadID = thread.id
        if task.destination == .newThread { task.threadMode = .continue }
    }

    private var projectOptions: [(UUID, String)] {
        var options = model.projects.map { ($0.id, $0.displayTitle) }
        if !options.contains(where: { $0.0 == task.projectID }) {
            options.append((task.projectID, String(localized: "Project unavailable")))
        }
        return options
    }

    @ViewBuilder
    private var triggerFields: some View {
        let _ = DiagnosticActivity.shared.count("AutomationEditor.triggerFields")
        switch kind {
        case .once:
            DatePicker("Run at", selection: $date)
        case .fixedTime:
            DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
                .environment(\.timeZone, timeZone)
            Text(verbatim: timeZone.identifier).t3Font(.caption).foregroundStyle(.secondary)
            HStack {
                ForEach(Array(Calendar.current.shortWeekdaySymbols.enumerated()), id: \.offset) { day, name in
                    Toggle(isOn: Binding(get: { weekdays.isEmpty || weekdays.contains(day) }, set: { enabled in
                        if weekdays.isEmpty { weekdays = Set(0...6) }
                        if enabled { weekdays.insert(day) }
                        else if weekdays.count > 1 { weekdays.remove(day) }
                    })) { Text(verbatim: name) }
                    .toggleStyle(.button)
                }
            }
        case .interval:
            TextField("Interval in seconds", value: $interval, format: .number)
        case .issue, .pullRequest:
            TextField("GitHub label (optional)", text: $label)
        }
    }

    private func promptEditor(_ title: LocalizedStringKey, text: Binding<String>) -> some View {
        let _ = DiagnosticActivity.shared.count("AutomationEditor.promptEditor")
        return VStack(alignment: .leading, spacing: 4) {
            Text(title)
            TextEditor(text: text)
                .accessibilityLabel(Text(title))
                .frame(minHeight: 74)
                .border(.quaternary)
        }
    }

    private func save() {
        var draft = task
        switch kind {
        case .once: draft.trigger = .once(date)
        case .interval: draft.trigger = .interval(seconds: interval)
        case .fixedTime:
            var calendar = Calendar.current
            calendar.timeZone = timeZone
            let clock = calendar.dateComponents([.hour, .minute], from: time)
            draft.trigger = .fixedTime(hour: clock.hour ?? 9, minute: clock.minute ?? 0,
                                       weekdays: weekdays.count == 7 ? [] : weekdays, timeZone: timeZone.identifier)
        case .issue: draft.trigger = .github(kind: .issue, label: label)
        case .pullRequest: draft.trigger = .github(kind: .pullRequest, label: label)
        }
        draft.fixPrompt = fixPrompt
        do {
            try model.saveAutomation(draft)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

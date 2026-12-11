import SwiftUI

/// Settings → Threads (T3 Code's ThreadsSettingsPanel): New projects, New threads, Snooze and Text generation.
/// The scope sentence picks All projects or one project; New threads and Response streaming edit that project's
/// override. Automatic thread titles apply to all projects.
struct ThreadsSettingsView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var request: SettingsRequest
    var settingsFocus: FocusState<SettingsFocus?>.Binding
    @State private var baseDirectoryError: String?

    private var project: Project? { model.projects.first { $0.id == request.projectID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            if project == nil {
                SettingsSection("New projects") {
                    SettingsRow("Add project starts in", description: "Leave empty to use \"~/\" when the Add Project browser opens.",
                                reset: model.workspace.addProjectBaseDirectory == nil ? nil :
                                    SettingsResetButton("Reset add project base directory to default",
                                                        id: "reset-add-project-starts-in") {
                                        commitBaseDirectory("")
                                    }) {
                        SettingsDraftField("Add project base directory", value: model.workspace.addProjectBaseDirectory ?? "",
                                           placeholder: "~/", width: 288,
                                           target: (.addProjectStartsIn, settingsFocus)) { value in
                            commitBaseDirectory(WorktreeDirectory.replacingPastedPath(previous: "", next: value))
                        }
                    } detail: {
                        if let baseDirectoryError {
                            SettingsMessage(baseDirectoryError).accessibilityIdentifier("add-project-starts-in-error")
                        }
                    }
                }
            }
            SettingsSection("New threads") {
                DefaultModelRow(model: model, project: project, settingsFocus: settingsFocus)
                if project == nil {
                    SettingsDivider()
                    NewThreadModelPriorityRow(model: model, settingsFocus: settingsFocus)
                }
                SettingsDivider()
                DefaultWorkspaceRow(model: model, project: project, settingsFocus: settingsFocus)
            }
            if let project {
                ProjectPermissionsSection(model: model, project: project, targetProvider: request.destination.provider,
                                          settingsFocus: settingsFocus)
                    .id(project.id)
            } else {
                ThreadPullRequestSettingsView(model: model, settingsFocus: settingsFocus)
                PullRequestWatchSettingsView(model: model, settingsFocus: settingsFocus)
                ToolApprovalSettingsView(model: model, settingsFocus: settingsFocus)
                SnoozeOptionsSettingsView(model: model, settingsFocus: settingsFocus)
            }
            SettingsSection("Text generation") {
                ResponseStreamingRow(model: model, project: project, settingsFocus: settingsFocus)
                if project == nil {
                    SettingsDivider()
                    ThreadTitleSettingsRows(model: model, settingsFocus: settingsFocus)
                }
            }
        }
    }

    private func commitBaseDirectory(_ value: String) {
        do {
            try model.updateAddProjectBaseDirectory(value)
            baseDirectoryError = nil
        } catch {
            baseDirectoryError = error.localizedDescription
        }
    }
}

private struct ThreadPullRequestSettingsView: View {
    @ObservedObject var model: WorkspaceModel
    let settingsFocus: FocusState<SettingsFocus?>.Binding
    @State private var error: String?

    private var preferences: ThreadPullRequestPreferences { model.workspace.threadPullRequests }

    var body: some View {
        SettingsSection("Pull requests") {
            toggle(String(localized: "Automatically watch linked pull requests"),
                   description: String(localized: "Start watching open pull requests when they are linked to a thread."),
                   key: \.watchNewLinks, anchor: .watchNewPullRequestLinks)
            SettingsDivider()
            toggle(String(localized: "Proactive pull request panels"),
                   description: String(localized: "Open the right panel when a thread gets a linked pull request."),
                   key: \.proactivePanels, anchor: .proactivePullRequestPanels)
            SettingsDivider()
            toggle(String(localized: "Auto-settle merged threads"),
                   description: String(localized: "Move a thread to Settled when its linked pull requests finish. Closed pull requests also qualify."),
                   key: \.settleOnMerge, anchor: .autoSettleOnMerge)
            SettingsDivider()
            let title = String(localized: "Auto-settle inactive threads")
            SettingsRow(title, description: "Move threads to Settled after a period without activity.",
                        reset: preferences.inactivityDays == nil ? nil :
                            SettingsResetButton("Reset to default", id: "reset-auto-settle-inactivity") {
                                set(\.inactivityDays, nil)
                            }) {
                SettingsSwitch(title, isOn: Binding(
                    get: { preferences.inactivityDays != nil },
                    set: { set(\.inactivityDays, $0 ? ThreadPullRequestPreferences.defaultInactivityDays : nil) }
                ))
                .settingsTarget(.autoSettleInactivity, focus: settingsFocus)
            }
            if let days = preferences.inactivityDays {
                SettingsDivider()
                SettingsRow("Days before auto-settle") {
                    Stepper(value: Binding(get: { days }, set: { set(\.inactivityDays, $0) }),
                            in: ThreadPullRequestPreferences.inactivityDayRange) {
                        Text("\(days.formatted()) days").t3Font(.callout)
                    }
                    .accessibilityIdentifier("auto-settle-inactivity-days")
                }
            }
            SettingsDivider()
            toggle(String(localized: "Keep threads with a linked pull request"),
                   description: String(localized: "Exclude these threads from inactivity-based settlement. Merge and close can still settle them."),
                   key: \.keepPullRequests, anchor: .autoSettleKeepPullRequests)
            if let error { SettingsMessage(error).padding(.horizontal, 16) }
        }
    }

    private func toggle(_ title: String, description: String, key: WritableKeyPath<ThreadPullRequestPreferences, Bool>,
                        anchor: SettingsAnchor) -> some View {
        let initial = ThreadPullRequestPreferences.defaults[keyPath: key]
        return SettingsRow(title, description: description,
                           reset: preferences[keyPath: key] == initial ? nil :
                            SettingsResetButton("Reset to default", id: "reset-\(anchor.rawValue)") { set(key, initial) }) {
            SettingsSwitch(title, isOn: Binding(get: { preferences[keyPath: key] }, set: { set(key, $0) }))
                .settingsTarget(anchor, focus: settingsFocus)
        }
    }

    private func set<Value>(_ key: WritableKeyPath<ThreadPullRequestPreferences, Value>, _ value: Value) {
        var updated = preferences
        updated[keyPath: key] = value
        do {
            try model.updateThreadPullRequestPreferences(updated)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// "Watched pull request changes": what a watch does with each change it finds. tncode's addition.
private struct PullRequestWatchSettingsView: View {
    @ObservedObject var model: WorkspaceModel
    let settingsFocus: FocusState<SettingsFocus?>.Binding
    @State private var error: String?

    private var preferences: ThreadPullRequestPreferences { model.workspace.threadPullRequests }

    var body: some View {
        SettingsSection("Watched pull request changes", plain: true) {
            SettingsSection {
                ForEach(PullRequestWatchEvent.allCases) { event in
                    if event != PullRequestWatchEvent.allCases.first { SettingsDivider() }
                    row(event)
                }
            }
            SettingsMessage(String(localized: "Report starts a turn in which the agent reads the change and replies without changing anything. Fix automatically also lets it commit and push to the pull request's branch. A watch an agent starts reports every change. Checks awaiting approval, merge queue removals and checks that never start are always reported."),
                            isError: false)
                .padding(.horizontal, 16)
            if let error { SettingsMessage(error).padding(.horizontal, 16) }
        }
    }

    private func row(_ event: PullRequestWatchEvent) -> some View {
        let value = preferences.reaction(to: event)
        let identifier = "pull-request-watch-\(event.rawValue)"
        let select = T3Select(event.title, selection: Binding(get: { value }, set: { set($0, for: event) }),
                              options: event.reactions.map { ($0, $0.title) }, width: nil, minWidth: 144, verbatim: true,
                              optionIdentifier: { "\(identifier)-\($0.rawValue)" })
        return SettingsRow(event.title, description: event.summary,
                           reset: value == event.defaultReaction ? nil :
                            SettingsResetButton("Reset to default", id: "reset-\(identifier)") {
                                set(event.defaultReaction, for: event)
                            }) {
            if event == PullRequestWatchEvent.allCases.first {
                select.settingsTarget(.pullRequestWatchReactions, focus: settingsFocus, identifier: identifier)
            } else {
                select.accessibilityIdentifier(identifier)
            }
        }
    }

    private func set(_ reaction: PullRequestWatchReaction, for event: PullRequestWatchEvent) {
        var updated = preferences
        updated.setReaction(reaction, to: event)
        do {
            try model.updateThreadPullRequestPreferences(updated)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension PullRequestWatchEvent {
    var title: String {
        switch self {
        case .conflicts: String(localized: "Merge conflicts appear")
        case .failedChecks: String(localized: "Checks fail")
        case .feedback: String(localized: "New comments or reviews arrive")
        case .passedChecks: String(localized: "All checks pass")
        case .closed: String(localized: "Merged or closed")
        }
    }

    var summary: String {
        switch self {
        case .conflicts:
            String(localized: "Fix automatically merges the base branch and pushes the resolution, without a rebase or force push.")
        case .failedChecks:
            String(localized: "Fix automatically reads the failure and pushes a fix. After 3 fixes that leave checks failing, it reports instead.")
        case .feedback:
            String(localized: "Comments, line comments and reviews from other accounts, bots included.")
        case .passedChecks:
            String(localized: "Every check on the latest commit has finished without a failure.")
        case .closed:
            String(localized: "The watch ends either way.")
        }
    }
}

extension PullRequestWatchReaction {
    var title: String {
        switch self {
        case .ignore: String(localized: "Do nothing")
        case .report: String(localized: "Report")
        case .act: String(localized: "Fix automatically")
        }
    }
}

/// "Tool approvals": which of tncode's own tools (`AppToolApproval`) stop for approval when an agent calls them.
/// tncode's addition; T3 Code asks before none of them.
private struct ToolApprovalSettingsView: View {
    @ObservedObject var model: WorkspaceModel
    let settingsFocus: FocusState<SettingsFocus?>.Binding
    @State private var error: String?

    var body: some View {
        SettingsSection("Tool approvals", plain: true) {
            SettingsSection {
                ForEach(AppToolApproval.allCases) { tool in
                    if tool != AppToolApproval.allCases.first { SettingsDivider() }
                    row(tool)
                }
            }
            SettingsMessage(String(localized: "Agents ask before using the tools turned on here, except pull request and issue tools in Full access. A tool turned off runs without asking in every permission mode."),
                            isError: false)
                .padding(.horizontal, 16)
            if let error { SettingsMessage(error).padding(.horizontal, 16) }
        }
    }

    private func row(_ tool: AppToolApproval) -> some View {
        let asks = model.workspace.asksApproval(forTool: tool.rawValue)
        return SettingsRow(tool.title, description: tool.rawValue,
                           reset: asks ? nil :
                            SettingsResetButton("Reset to default", id: "reset-tool-approval-\(tool.rawValue)") {
                                set(tool, asks: true)
                            }) {
            SettingsSwitch(tool.title, isOn: Binding(get: { asks }, set: { set(tool, asks: $0) }))
                .modifier(OptionalSettingsTarget(target: tool == AppToolApproval.allCases.first
                                                    ? (.toolApprovals, settingsFocus) : nil))
        }
    }

    private func set(_ tool: AppToolApproval, asks: Bool) {
        do {
            try model.updateToolApproval(tool, asks: asks)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// "Model": the provider and model new threads start with, plus its reasoning effort.
struct DefaultModelRow: View {
    @ObservedObject var model: WorkspaceModel
    let project: Project?
    var settingsFocus: FocusState<SettingsFocus?>.Binding?

    private var current: ModelSettings { model.selectableModel(project?.modelOverride ?? model.workspace.model) }
    private var scope: ModelSettingsScope { project.map { .project($0.id) } ?? .workspace }

    var body: some View {
        let options = model.defaultModelOptions(current: current)
        let selected = options.first { $0.id == current.identity }
        let status = statusLine(selected)
        let effort = model.effort(for: current)
        SettingsRow("Model",
                    description: rowDescription,
                    status: status,
                    reset: project?.modelOverride == nil ? nil :
                        SettingsResetButton("Reset default model to default", id: "reset-model-override") { reset() }) {
            SettingsModelPickerButton(model: model, title: "Default model", current: current, choose: choose,
                                      chooseLevel: { level in chooseLevel(level, effort: effort) }, chooseOption: apply)
                .modifier(OptionalSettingsTarget(target: settingsFocus.map { (SettingsAnchor.defaultModel, $0) }))
                .accessibilityIdentifier(SettingsAnchor.defaultModel.rawValue)
            if effort.isChoosable && status == nil {
                ThinkingLevelPicker(effort: effort) { level in chooseLevel(level, effort: effort) }
            }
        }
    }

    /// A pick in a composer comes before this model, and before a project's own one unless Start new threads with
    /// puts projects first.
    private var rowDescription: String {
        guard project != nil else {
            return String(localized: "Model for new threads until you pick one in a composer. Projects can override it.")
        }
        return model.workspace.newThreadModelPriority == .project
            ? String(localized: "Model for new threads in this project.")
            : String(localized: "Model for new threads in this project until you pick one in a composer.")
    }

    private func statusLine(_ option: ComposerModelOption?) -> String? {
        let preferences = model.workspace.preferences(for: current.provider)
        let name = preferences.displayName ?? current.provider.label
        if !preferences.isEnabled { return String(localized: "\(name) is turned off.") }
        return option?.unavailableReason
    }

    private func chooseLevel(_ level: ModelSettings.ThinkingLevel, effort: ModelEffort) {
        guard level != effort.selected else { return }
        var next = current
        next.thinkingLevel = level
        apply(next)
    }

    private func choose(_ option: ComposerModelOption) {
        var next = option.settings
        if next.provider != .local {
            next.thinkingLevel = current.thinkingLevel
            next.options = current.options
        }
        apply(next)
    }

    /// A failure shows T3 Code's "Default model not saved" toast.
    private func apply(_ settings: ModelSettings) {
        do {
            try model.applySettings(settings, in: scope, newKey: "", removeKey: false)
        } catch {
            model.toasts.error(String(localized: "Default model not saved"), error)
        }
    }

    private func reset() {
        guard let project else { return }
        do {
            try model.resetProjectModel(project.id)
        } catch {
            model.toasts.error(String(localized: "Default model not saved"), error)
        }
    }
}

/// Reasoning effort beside a model picker: gauge icon and level, opening a menu (T3 Code's TraitsPicker).
struct ThinkingLevelPicker: View {
    let effort: ModelEffort
    let choose: (ModelSettings.ThinkingLevel) -> Void

    private var level: ModelSettings.ThinkingLevel { effort.selected }

    var body: some View {
        // TraitsMenuContent: the group label, then one radio row per level with a "Default" badge.
        T3MenuButton(placement: T3PopupPlacement(align: .start), items: {
            [.label("Effort")] + effort.levels.map { option in
                .radio(option.label, verbatim: true, badge: option == effort.defaultLevel ? "Default" : nil,
                       selected: option == level, identifier: "default-thinking-level-\(option.rawValue)") {
                    choose(option)
                }
            }
        }) { _ in
            HStack(spacing: 6) {
                LucideIcon(.gauge, size: 16)
                Text(level.label).lineLimit(1)
            }
            .modifier(SettingsPickerTriggerChrome())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(Text("Reasoning effort: \(level.label)"))
        .accessibilityIdentifier("default-thinking-level")
    }
}

private struct ProjectPermissionsSection: View {
    @ObservedObject var model: WorkspaceModel
    let project: Project
    let targetProvider: Provider?
    let settingsFocus: FocusState<SettingsFocus?>.Binding
    @State private var error: String?

    var body: some View {
        let providers = model.instanceOrder
        let destination = targetProvider ?? providers.first
        SettingsSection("Permissions by provider") {
            ForEach(providers) { provider in
                if provider != providers.first { SettingsDivider() }
                row(provider, isDestination: provider == destination)
            }
            if let error { SettingsMessage(error).padding(.horizontal, 16) }
        }
    }

    private func row(_ provider: Provider, isDestination: Bool) -> some View {
        let base = model.workspace.basePermission(for: provider)
        let title = provider.instanceTitle(displayName: model.workspace.preferences(for: provider).displayName)
        let options: [(ToolPermission?, String)] = [(nil, String(localized: "Use base setting"))]
            + ToolPermission.offered(by: provider).map { ($0, $0.title) }
        let identifier = "project-provider-permissions-\(provider.rawValue)"
        let selection = Binding(get: { project.permissionOverride(for: provider)?.compatible(with: provider) },
                                set: { set($0, for: provider) })
        let select = T3Select(title, selection: selection, options: options, width: 224, verbatim: true,
                             nativeAccessibility: false, optionIdentifier: { "\(identifier)-\($0?.rawValue ?? "base")" })
        return SettingsRow(title, description: String(localized: "Base setting: \(base.title)")) {
            if isDestination {
                select.settingsTarget(.projectPermissions, focus: settingsFocus, identifier: identifier)
            } else {
                select.accessibilityIdentifier(identifier)
            }
        }
    }

    private func set(_ permission: ToolPermission?, for provider: Provider) {
        do {
            try model.updateToolPermission(permission, for: provider, inProject: project.id)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// "Start new threads with": whether a new draft takes the model last picked in a composer or its project's own
/// model first, for all projects.
private struct NewThreadModelPriorityRow: View {
    @ObservedObject var model: WorkspaceModel
    var settingsFocus: FocusState<SettingsFocus?>.Binding
    @State private var error: String?

    private var value: NewThreadModelPriority { model.workspace.newThreadModelPriority ?? .initial }

    var body: some View {
        SettingsRow("Start new threads with", description: value.summary,
                    reset: model.workspace.newThreadModelPriority == nil ? nil :
                        SettingsResetButton("Reset new thread model to default", id: "reset-new-thread-model") {
                            set(.initial)
                        }) {
            T3Select("Start new threads with", selection: Binding(get: { value }, set: { set($0) }),
                     options: NewThreadModelPriority.allCases.map { ($0, $0.title) }, width: nil, minWidth: 144,
                     optionIdentifier: { "new-thread-model-\($0.rawValue)" })
                .settingsTarget(.newThreadModel, focus: settingsFocus)
                .accessibilityIdentifier(SettingsAnchor.newThreadModel.rawValue)
        } detail: {
            if let error { SettingsMessage(error) }
        }
    }

    private func set(_ priority: NewThreadModelPriority) {
        do {
            try model.updateNewThreadModelPriority(priority)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// "Response streaming": how replies show while the agent writes them, for All projects or one project.
private struct ResponseStreamingRow: View {
    @ObservedObject var model: WorkspaceModel
    let project: Project?
    var settingsFocus: FocusState<SettingsFocus?>.Binding
    @State private var error: String?

    private var value: ResponseStreamingMode { model.workspace.responseStreaming(forProject: project?.id) }
    private var canReset: Bool {
        project.map { $0.responseStreamingMode != nil } ?? (model.workspace.responseStreamingMode != nil)
    }

    var body: some View {
        SettingsRow("Response streaming", description: value.summary,
                    reset: !canReset ? nil :
                        SettingsResetButton("Reset response streaming to default", id: "reset-response-streaming") {
                            set(nil)
                        }) {
            T3Select("Response streaming", selection: Binding(get: { value }, set: { set($0) }),
                     options: ResponseStreamingMode.allCases.map { ($0, $0.title) }, width: 224,
                     optionIdentifier: { "response-streaming-\($0.rawValue)" })
                .settingsTarget(.responseStreaming, focus: settingsFocus)
                .accessibilityIdentifier("response-streaming")
        } detail: {
            if let error { SettingsMessage(error) }
        }
    }

    /// Nil returns a project to All projects, or All projects to Show finished paragraphs.
    private func set(_ mode: ResponseStreamingMode?) {
        do {
            if let project {
                try model.updateResponseStreamingMode(mode, forProject: project.id)
            } else {
                try model.updateResponseStreamingMode(mode ?? .initial)
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// "Workspace": where new threads start, for All projects or one project (T3 Code's ProjectDefaultsSettings).
private struct DefaultWorkspaceRow: View {
    @ObservedObject var model: WorkspaceModel
    let project: Project?
    var settingsFocus: FocusState<SettingsFocus?>.Binding
    @State private var error: String?

    private var value: ThreadEnvMode { project?.threadEnvMode ?? model.workspace.defaultThreadEnvMode ?? .local }
    private var canReset: Bool {
        project.map { $0.threadEnvMode != nil } ?? (model.workspace.defaultThreadEnvMode != nil)
    }

    var body: some View {
        SettingsRow("Workspace",
                    description: project == nil ? "Where new threads start. Projects can override it."
                                                : "Where new threads in this project start.",
                    reset: !canReset ? nil :
                        SettingsResetButton("Reset default workspace to default", id: "reset-default-workspace") {
                            set(nil)
                        }) {
            T3Select("Default workspace", selection: Binding(get: { value }, set: { set($0) }),
                     options: ThreadEnvMode.allCases.map { ($0, $0.title) }, width: nil, minWidth: 144,
                     optionIdentifier: { "default-workspace-\($0.rawValue)" })
                .settingsTarget(.newThreads, focus: settingsFocus)
                .accessibilityIdentifier("default-workspace")
        } detail: {
            if let error { SettingsMessage(error) }
        }
    }

    /// Nil returns a project to All projects, or All projects to the current checkout.
    private func set(_ mode: ThreadEnvMode?) {
        do {
            if let project {
                try model.updateThreadEnvMode(mode, forProject: project.id)
            } else {
                try model.updateDefaultThreadEnvMode(mode ?? .local)
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension ToolPermission {
    var summary: String {
        switch self {
        case .supervised: String(localized: "Ask before commands and file changes.")
        case .autoAcceptEdits: String(localized: "Auto-approve edits, ask before other actions.")
        case .auto: String(localized: "The provider reviews eligible actions. You decide on remaining requests.")
        case .fullAccess: String(localized: "Allow commands and edits without prompts.")
        }
    }
}

/// Settings model and traits triggers: 28pt, bordered input chrome, regular 14pt text, no chevron.
struct SettingsPickerTriggerChrome: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func body(content: Content) -> some View {
        let palette = T3Palette(colorScheme, t3Themes)
        content
            .t3Font(size: 14)
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background {
                T3RoundedSurface(fill: palette.fieldFill, radius: 8, shadowOpacity: palette.isDark ? 0 : 0.05)
            }
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.input) }
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct SettingsPickerTriggerStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(SettingsPickerTriggerChrome())
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

/// A settings field's unsaved edit, kept apart from the stored value the field starts from.
struct SettingsFieldDraft: Equatable {
    private(set) var text: String?

    func shown(over value: String) -> String { text ?? value }

    /// Text the field reports. A report of what the field already shows is not an edit: the field writes its text
    /// back when editing ends, and right after a save that is still the value from before it. Taking it as an edit
    /// would show the old value again and store it the next time the field saves.
    mutating func edit(_ new: String, over value: String) {
        if new != shown(over: value) { text = new }
    }

    /// Ends the edit: the text to store, or nil when it leaves `value` as it is.
    mutating func finish(over value: String) -> String? {
        defer { text = nil }
        return text == value ? nil : text
    }
}

/// Text input that saves on Return or when focus leaves, like T3 Code's DraftInput. In Settings a click outside it
/// ends the edit (`SettingsClickOutsideEndsEditing`), and its row shows "Saved" once the stored value changes.
/// `secure` hides what is typed, like T3 Code's SecretInput.
struct SettingsDraftField: View {
    let title: String
    let value: String
    var placeholder: String = ""
    var width: CGFloat = 224
    var secure = false
    /// Settings search lands on this field.
    var target: (anchor: SettingsAnchor, focus: FocusState<SettingsFocus?>.Binding)?
    let commit: (String) -> Void
    @State private var draft = SettingsFieldDraft()
    @FocusState private var focused: Bool

    init(_ title: String, value: String, placeholder: String = "", width: CGFloat = 224, secure: Bool = false,
         target: (anchor: SettingsAnchor, focus: FocusState<SettingsFocus?>.Binding)? = nil,
         commit: @escaping (String) -> Void) {
        self.title = title
        self.value = value
        self.placeholder = placeholder
        self.width = width
        self.secure = secure
        self.target = target
        self.commit = commit
    }

    var body: some View {
        let text = Binding(get: { draft.shown(over: value) }, set: { draft.edit($0, over: value) })
        let prompt = placeholder.isEmpty ? nil : Text(verbatim: placeholder)
        Group {
            if secure {
                SecureField(text: text, prompt: prompt) { Text(localized: title) }
            } else {
                TextField(text: text, prompt: prompt) { Text(localized: title) }
            }
        }
        .labelsHidden()
        // The ring shows the edit is still open; it saves on Return or when focus leaves.
        .textFieldStyle(T3TextFieldStyle(focused: focused))
        .frame(width: width)
        .focused($focused)
        .onSubmit(save)
        .onChange(of: focused) { _, now in if !now { save() } }
        .onDisappear(perform: save)
        .settingsSaved(value)
        .accessibilityLabel(Text(localized: title))
        .modifier(OptionalSettingsTarget(target: target))
    }

    private func save() {
        if let text = draft.finish(over: value) { commit(text) }
    }
}

/// Model picker trigger for settings rows: the provider logo and model name, opening the composer's model
/// picker (T3 Code's ProviderModelPicker) without its permissions control.
struct SettingsModelPickerButton: View {
    @ObservedObject var model: WorkspaceModel
    let title: String
    let current: ModelSettings
    /// The level the model runs at when none is chosen; nil is the model's own default.
    var defaultLevel: ModelSettings.ThinkingLevel?
    var excludedProviders: Set<Provider> = []
    let choose: (ComposerModelOption) -> Void
    var chooseLevel: ((ModelSettings.ThinkingLevel) -> Void)?
    /// Saves the settings with one of the model's options chosen.
    var chooseOption: ((ModelSettings) -> Void)?
    @State private var picking = false
    @Environment(\.closeSettings) private var closeSettings

    var body: some View {
        let name = model.modelName(current)
        Button { picking.toggle() } label: {
            HStack(spacing: 6) {
                ProviderInstanceIcon(provider: current.provider,
                                     accent: model.workspace.preferences(for: current.provider).accentColor)
                    .frame(width: 16, height: 16)
                Text(verbatim: name).lineLimit(1)
            }
        }
        .buttonStyle(SettingsPickerTriggerStyle())
        .help(name)
        .accessibilityLabel(Text("\(NSLocalizedString(title, comment: "")): \(name)"))
        .t3Popup(isPresented: $picking, placement: T3PopupPlacement(align: .start)) {
            ComposerModelPicker(
                providers: model.defaultModelProviders(current: current).filter { !excludedProviders.contains($0.provider) },
                favorites: model.favoriteModels, current: current, currentName: name,
                effort: model.effort(for: current, defaultLevel: defaultLevel),
                options: model.modelOptions(for: current), disabled: false,
                choose: { option in
                    picking = false
                    choose(option)
                }, chooseLevel: { level in chooseLevel?(level) },
                chooseOption: { id, value in
                    if let next = model.choosingModelOption(id, value, in: current) { chooseOption?(next) }
                },
                toggleFavorite: { model.toggleFavoriteModel($0) },
                openSetup: { _ in picking = false }, close: { picking = false })
            .frame(width: ComposerModelPicker.width, height: ComposerModelPicker.height)
        }
    }
}

private struct OptionalSettingsTarget: ViewModifier {
    let target: (anchor: SettingsAnchor, focus: FocusState<SettingsFocus?>.Binding)?

    func body(content: Content) -> some View {
        if let target { content.settingsTarget(target.anchor, focus: target.focus) } else { content }
    }
}

import SwiftUI

struct PullRequestGuideSettingsView: View {
    @ObservedObject var model: WorkspaceModel
    let settingsFocus: FocusState<SettingsFocus?>.Binding
    @State private var instructions: String
    @State private var error: String?
    @FocusState private var editingInstructions: Bool

    init(model: WorkspaceModel, settingsFocus: FocusState<SettingsFocus?>.Binding) {
        self.model = model
        self.settingsFocus = settingsFocus
        _instructions = State(initialValue: model.pullRequestGuideSettings.instructions)
    }

    private var settings: PullRequestGuideSettings { model.pullRequestGuideSettings }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideSettingsView.body")
        SettingsSection("Review guides") {
            SettingsRow("Enable review guides",
                        description: "Add a Guide tab to pull requests. The model runs when you write or rewrite a guide.") {
                SettingsSwitch("Enable review guides", isOn: Binding(
                    get: { settings.isEnabled },
                    set: { enabled in save { $0.isEnabled = enabled } }
                ))
                .settingsTarget(.reviewGuides, focus: settingsFocus)
            }
            if settings.isEnabled {
                SettingsDivider()
                writerModelRow
                SettingsDivider()
                SettingsRow("Review guide instructions", description: "Optional preferences for what a guide emphasizes.") {
                    EmptyView()
                } detail: {
                    TextEditor(text: $instructions)
                        .t3Font(size: 14)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(minHeight: 92)
                        .modifier(T3FieldChrome(height: 92))
                        .focused($editingInstructions)
                        .accessibilityLabel("Review guide instructions")
                        .onChange(of: editingInstructions) { _, editing in
                            if !editing { save { $0.instructions = instructions } }
                        }
                        .onDisappear { save { $0.instructions = instructions } }
                }
            }
            if let error { SettingsMessage(error) }
        }
    }

    private var writerModelRow: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestGuideSettingsView.writerModelRow")
        let current = model.selectableModel(settings.model ?? model.effectiveModel)
        return SettingsRow("Review guide model",
                           description: "When a separate model is off, guides use the active model.") {
            if settings.model != nil {
                SettingsModelPickerButton(model: model, title: "Review guide model", current: current,
                                          defaultLevel: .conversationDefault, choose: { option in
                    save { $0.model = option.settings }
                }, chooseLevel: { level in
                    var next = current
                    next.thinkingLevel = level
                    save { $0.model = next }
                }, chooseOption: { next in save { $0.model = next } })
            }
            SettingsSwitch("Use a separate review guide model", isOn: Binding(
                get: { settings.model != nil },
                set: { separate in
                    let options = model.defaultModelOptions(current: current)
                    let first = options.first { $0.settings.provider != .copilot && $0.unavailableReason == nil }
                    save { $0.model = separate ? (first?.settings ?? current) : nil }
                }
            ))
        }
    }

    private func save(_ change: (inout PullRequestGuideSettings) -> Void) {
        var next = settings
        change(&next)
        do {
            try model.savePullRequestGuideSettings(next)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

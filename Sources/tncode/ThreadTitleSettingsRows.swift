import SwiftUI

struct ThreadTitleSettingsRows: View {
    @ObservedObject var model: WorkspaceModel
    let settingsFocus: FocusState<SettingsFocus?>.Binding
    @State private var error: String?

    private var settings: ThreadTitleSettings { model.threadTitleSettings }

    var body: some View {
        SettingsRow("Automatic thread titles",
                    description: "Generate titles from the conversation. Manually named threads keep their titles.") {
            SettingsSwitch("Automatic thread titles", isOn: Binding(
                get: { settings.enabled },
                set: { save(\.enabled, $0) }
            ))
            .settingsTarget(.automaticThreadTitles, focus: settingsFocus)
        }
        SettingsDivider()
        SettingsRow("Thread title update interval",
                    description: "Generate a title after the first message, then after this many additional messages. Use 0 for the first message only.",
                    reset: settings.interval == 0 ? nil :
                        SettingsResetButton("Reset to default", id: "reset-thread-title-interval") { save(\.interval, 0) }) {
            SettingsDraftField("Thread title update interval", value: String(settings.interval), width: 92,
                               target: (.threadTitleInterval, settingsFocus)) { value in
                guard let interval = Int(value.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    error = String(localized: "Enter zero or a positive whole number.")
                    return
                }
                save(\.interval, interval)
            }
        }
        SettingsDivider()
        modelRow
        if let error { SettingsMessage(error).padding(.horizontal, 16).padding(.bottom, 12) }
    }

    private var modelRow: some View {
        let current = settings.model ?? model.effectiveModel
        let options = model.defaultModelOptions(current: current)
        let first = options.first {
            $0.settings.provider != .copilot && $0.unavailableReason == nil
                && model.workspace.preferences(for: $0.settings.provider).isEnabled
        }
        let status: String?
        if let configured = settings.model {
            status = model.workspace.preferences(for: configured.provider).isEnabled
                ? options.first { $0.id == configured.identity }?.unavailableReason
                : String(localized: "\(model.providerTitle(configured.provider)) is turned off.")
        } else {
            status = first == nil ? String(localized: "Set up a supported provider to use a separate model.") : nil
        }
        return SettingsRow("Thread title model",
                           description: "By default, use the thread’s model. GitHub Copilot does not support automatic thread titles.",
                           status: status) {
            if let configured = settings.model {
                SettingsModelPickerButton(model: model, title: "Thread title model", current: configured,
                                          defaultLevel: .commitMessageDefault, excludedProviders: [.copilot],
                                          choose: { save(\.model, $0.settings) },
                                          chooseLevel: { level in
                    var next = configured
                    next.thinkingLevel = level
                    save(\.model, next)
                }, chooseOption: { save(\.model, $0) })
                .accessibilityIdentifier("thread-title-model-picker")
            }
            SettingsSwitch("Use a separate thread title model", isOn: Binding(
                get: { settings.model != nil },
                set: { save(\.model, $0 ? first?.settings : nil) }
            ))
            .settingsTarget(.threadTitleModel, focus: settingsFocus)
            .disabled(settings.model == nil && first == nil)
        }
    }

    private func save<Value>(_ keyPath: WritableKeyPath<ThreadTitleSettings, Value>, _ value: Value) {
        var updated = settings
        updated[keyPath: keyPath] = value
        do {
            try model.saveThreadTitleSettings(updated)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

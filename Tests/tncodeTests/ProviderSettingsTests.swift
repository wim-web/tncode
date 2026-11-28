import XCTest
@testable import tncode

@MainActor
final class ProviderSettingsTests: XCTestCase {
    private func makeModel(_ workspace: Workspace) throws -> (WorkspaceModel, URL) {
        let root = FileManager.default.temporaryDirectory.appending(path: "provider-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let index = root.appendingPathComponent(WorkspaceStore.indexName)
        try JSONEncoder().encode(workspace).write(to: index)
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.provider-settings-test",
                                   piAgentDirectory: root.appendingPathComponent("pi"),
                                   credentialExists: { $0 == Provider.anthropic.rawValue },
                                   readCredential: { _ in nil })
        XCTAssertNil(model.startupFailure)
        return (model, root)
    }

    func testPreferencesSaveOnlyWhatDiffersFromDefaults() throws {
        let (model, root) = try makeModel(Workspace(model: .chatGPT, welcomeCompleted: true))
        defer { try? FileManager.default.removeItem(at: root) }
        try model.updateProviderPreferences(.local) {
            $0.enabled = true
            $0.displayName = "  "
            $0.endpoint = " http://127.0.0.1:9999/v1 "
            $0.customModels = []
        }
        XCTAssertEqual(model.workspace.providers,
                       [Provider.local.rawValue: ProviderPreferences(endpoint: "http://127.0.0.1:9999/v1")])

        try model.updateProviderPreferences(.local) { $0 = $0.withoutCustomizations }
        XCTAssertNil(model.workspace.providers)
        let saved = try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: root.appendingPathComponent(WorkspaceStore.indexName)))
        XCTAssertNil(saved.providers)
    }

    func testCustomModelsJoinThePickerAndDisabledInstancesLeaveIt() throws {
        let (model, root) = try makeModel(Workspace(model: .chatGPT, welcomeCompleted: true))
        defer { try? FileManager.default.removeItem(at: root) }
        try model.updateProviderPreferences(.anthropic) {
            $0.customModels = ["claude-custom"]
            $0.displayName = "Work Anthropic"
        }
        try model.updateProviderPreferences(.local) {
            $0.customModels = ["llama-a"]
            $0.endpoint = "http://127.0.0.1:9999/v1"
        }
        var options = model.defaultModelOptions(current: model.workspace.model)
        let anthropic = try XCTUnwrap(options.first { $0.settings.provider == .anthropic && $0.settings.model == "claude-custom" })
        XCTAssertEqual(anthropic.detail, "Work Anthropic")
        XCTAssertNil(anthropic.unavailableReason)
        let local = try XCTUnwrap(options.first { $0.settings.provider == .local && $0.settings.model == "llama-a" })
        XCTAssertEqual(local.settings.endpoint, "http://127.0.0.1:9999/v1")

        try model.updateProviderPreferences(.anthropic) { $0.enabled = false }
        options = model.defaultModelOptions(current: model.workspace.model)
        XCTAssertFalse(options.contains { $0.settings.provider == .anthropic })
        XCTAssertEqual(model.providerStatus(.anthropic).key, .disabled)
        // The model in use stays listed even when its instance is turned off.
        try model.updateProviderPreferences(.piCodex) { $0.enabled = false }
        XCTAssertTrue(model.defaultModelOptions(current: model.workspace.model).contains { $0.settings.provider == .piCodex })
    }

    func testChatGPTHasOneEntry() throws {
        let (model, root) = try makeModel(Workspace(model: .chatGPT, welcomeCompleted: true))
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(Provider.instanceOrder, [.piCodex, .piAnthropic, .piCopilot, .openai, .anthropic, .local])
        let agent = root.appendingPathComponent("pi")
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        let login = #"{"type":"oauth","access":"a","refresh":"r","expires":1}"#
        try Data(#"{"openai-codex":\#(login),"openai":\#(login),"anthropic":\#(login)}"#.utf8)
            .write(to: agent.appendingPathComponent("auth.json"))
        XCTAssertEqual(Set(model.piLogins.profiles().map(\.provider)), [.piCodex, .piOpenAI, .piAnthropic])

        let offered = Set(model.defaultModelOptions(current: .chatGPT).map(\.settings.provider))
        XCTAssertTrue(offered.contains(.piCodex))
        XCTAssertTrue(offered.contains(.piAnthropic))
        XCTAssertFalse(offered.contains(.piOpenAI))
        XCTAssertFalse(model.composerModelOptions().contains { $0.settings.provider.isRetired })
        // A default saved with Pi's second ChatGPT sign-in keeps running on it.
        let saved = try XCTUnwrap(model.piLogins.profiles().first { $0.provider == .piOpenAI })
        XCTAssertTrue(model.defaultModelOptions(current: saved).contains { $0.settings.identity == saved.identity })
        XCTAssertTrue(model.hasCredential(for: saved))
        XCTAssertEqual(Provider.piOpenAI.signInProvider, .piCodex)
        XCTAssertEqual(Provider.openai.signInProvider, .piCodex)
    }

    func testCodexSettingsOpenOnChatGPTThroughPi() throws {
        let decoded = try JSONDecoder().decode(ModelSettings.self, from: Data(
            #"{"provider":"codex-app-server","model":"auto","thinkingLevel":"high","endpoint":"http://127.0.0.1:11434/v1","contextWindow":8192}"#.utf8))
        XCTAssertEqual(decoded, ModelSettings(provider: .piCodex, model: Provider.piCodex.defaultModel, thinkingLevel: .high))
        let chosen = try JSONDecoder().decode(ModelSettings.self, from: Data(#"{"provider":"codex-app-server","model":"gpt-6.1-sol"}"#.utf8))
        XCTAssertEqual(chosen.model, "gpt-6.1-sol")

        // A workspace saved with Codex as its default opens on ChatGPT and the ChatGPT account saved in Pi.
        let root = FileManager.default.temporaryDirectory.appending(path: "provider-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = root.appendingPathComponent("pi")
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        try Data(#"{"openai-codex":{"type":"oauth","access":"a","refresh":"r","expires":1,"accountId":"saved"}}"#.utf8)
            .write(to: agent.appendingPathComponent("auth.json"))
        let index = String(decoding: try JSONEncoder().encode(Workspace(model: .chatGPT, welcomeCompleted: true)), as: UTF8.self)
            .replacingOccurrences(of: Provider.piCodex.rawValue, with: ModelSettings.retiredCodexProvider)
            .replacingOccurrences(of: Provider.piCodex.defaultModel, with: "auto")
        XCTAssertTrue(index.contains(ModelSettings.retiredCodexProvider))
        try Data(index.utf8).write(to: root.appendingPathComponent(WorkspaceStore.indexName))
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.provider-settings-test", piAgentDirectory: agent,
                                   credentialExists: { _ in false }, readCredential: { _ in nil })
        XCTAssertNil(model.startupFailure)
        XCTAssertEqual(model.workspace.model.provider, .piCodex)
        XCTAssertEqual(model.workspace.model.model, Provider.piCodex.defaultModel)
        XCTAssertTrue(model.hasCredential(for: model.workspace.model))
    }

    func testStatusFollowsTheInstanceCredentials() throws {
        let (model, root) = try makeModel(Workspace(model: .chatGPT, welcomeCompleted: true))
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(model.providerStatus(.anthropic).key, .ready)
        XCTAssertEqual(model.providerStatus(.openai).key, .warning)
        XCTAssertEqual(model.providerStatus(.piCopilot).key, .warning)
        XCTAssertEqual(model.providerStatus(.local).key, .ready)
        XCTAssertEqual(model.providerStatus(.piCodex).key, .warning)
    }

    func testDefaultToolPermissionAppliesToNewProjectsOnly() throws {
        let existing = Project(id: UUID(), path: "/tmp", title: "Existing")
        let (model, root) = try makeModel(Workspace(projects: [existing], model: .chatGPT, welcomeCompleted: true))
        defer { try? FileManager.default.removeItem(at: root) }
        try model.updateDefaultToolPermission(.supervised)
        XCTAssertEqual(model.workspace.defaultToolPermission, .supervised)
        XCTAssertEqual(model.workspace.projects.first?.toolPermission, .readFiles)
        try model.updateToolPermission(.shellAndEdits, forProject: existing.id)
        XCTAssertEqual(model.workspace.projects.first?.toolPermission, .shellAndEdits)
        try model.updateDefaultToolPermission(.readFiles)
        XCTAssertNil(model.workspace.defaultToolPermission)
    }

    func testCheckedTimeReadsLikeT3Code() {
        let now = Date()
        XCTAssertEqual(ProviderCheckedTime.text(since: now.addingTimeInterval(-10), now: now), "just now")
        XCTAssertEqual(ProviderCheckedTime.text(since: now.addingTimeInterval(-125), now: now), "2m ago")
        XCTAssertEqual(ProviderCheckedTime.text(since: now.addingTimeInterval(-7200), now: now), "2h ago")
    }

    func testHexColorsRoundTripThroughHSV() {
        for hex in ["#2563eb", "#ff0000", "#00ff00", "#123456", "#000000", "#ffffff"] {
            XCTAssertEqual(HSV(hex: hex)?.hex, hex)
        }
        XCTAssertNil(HSV(hex: "2563eb"))
    }
}

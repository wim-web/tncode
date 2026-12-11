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

    func testProviderPermissionsSaveIndependentlyAndResetToBuiltIns() throws {
        let (model, root) = try makeModel(Workspace(model: .chatGPT, welcomeCompleted: true))
        defer { try? FileManager.default.removeItem(at: root) }
        let index = root.appendingPathComponent(WorkspaceStore.indexName)
        func saved() throws -> Workspace {
            try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: index))
        }

        try model.updateProviderPreferences(.codex) { $0.toolPermission = .auto }
        try model.updateProviderPreferences(.opencode) { $0.toolPermission = .autoAcceptEdits }
        try model.updateProviderPreferences(.piCodex) { $0.toolPermission = .supervised }
        XCTAssertThrowsError(try model.updateProviderPreferences(.opencode) { $0.toolPermission = .auto })
        let workspace = try saved()
        XCTAssertEqual(workspace.preferences(for: .codex).toolPermission, .auto)
        XCTAssertEqual(workspace.preferences(for: .opencode).toolPermission, .autoAcceptEdits)
        XCTAssertEqual(workspace.preferences(for: .piCodex).toolPermission, .supervised)
        XCTAssertNil(workspace.preferences(for: .claude).toolPermission)

        try model.updateProviderPreferences(.codex) { $0 = $0.withoutCustomizations }
        try model.updateProviderPreferences(.piCodex) { $0.toolPermission = nil }
        XCTAssertEqual(try saved().providers, [Provider.opencode.rawValue: .init(toolPermission: .autoAcceptEdits)])
    }

    func testCustomModelsJoinThePickerAndDisabledInstancesLeaveIt() throws {
        let (model, root) = try makeModel(Workspace(model: .chatGPT, welcomeCompleted: true))
        defer { try? FileManager.default.removeItem(at: root) }
        try model.addPiProvider(.anthropic)
        try model.addPiProvider(.local)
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

    func testTurnedOffDefaultGivesWayToTheFirstReadyProvider() throws {
        // Workspaces saved before new ones started on ChatGPT default to an OpenAI API key.
        let saved = ModelSettings(provider: .openai, model: Provider.openai.defaultModel)
        let draft = Conversation(id: UUID(), title: "New thread", isDraft: true,
                                 modelSelection: ModelSettings(provider: .openai, model: "gpt-5-mini", thinkingLevel: .xhigh))
        let started = Conversation(id: UUID(), title: "Started", isDraft: false, historyModel: saved)
        let project = Project(id: UUID(), path: "/tmp", title: "Project", conversations: [draft, started])
        let (model, root) = try makeModel(Workspace(projects: [project], model: saved, welcomeCompleted: true))
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(model.effectiveModel, saved)
        // Only the rows in Settings › Providers stand in: the default's, then those added.
        XCTAssertEqual(model.piInstances, [.openai])
        try model.addPiProvider(.anthropic)
        try model.addPiProvider(.piCodex)
        XCTAssertEqual(model.piInstances, [.openai, .anthropic, .piCodex])

        // The Anthropic key is the first provider that is ready.
        try model.updateProviderPreferences(.openai) { $0.enabled = false }
        let anthropic = ModelSettings(provider: .anthropic, model: Provider.anthropic.defaultModel)
        XCTAssertEqual(model.effectiveModel, anthropic)
        XCTAssertEqual(model.modelSettings(for: draft, in: project), anthropic)
        // A thread that has started stays on the account its history belongs to.
        XCTAssertEqual(model.modelSettings(for: started, in: project), saved)
        XCTAssertEqual(model.workspace.model, saved)

        // Without a ready provider, the first one turned on: Codex, as in T3 Code, while its CLI is unchecked.
        try model.updateProviderPreferences(.anthropic) { $0.enabled = false }
        try model.updateProviderPreferences(.local) { $0.enabled = false }
        XCTAssertEqual(model.effectiveModel, ModelSettings(provider: .codex, model: Provider.codex.defaultModel))
        // On a model not hidden in Settings.
        for agent in [Provider.codex, .claude, .copilot] { try model.updateProviderPreferences(agent) { $0.enabled = false } }
        try model.updateProviderPreferences(.piCodex) {
            $0.hiddenModels = [Provider.piCodex.defaultModel]
            $0.modelOrder = [Provider.piCodex.defaultModel, "gpt-visible"]
        }
        XCTAssertEqual(model.effectiveModel, ModelSettings(provider: .piCodex, model: "gpt-visible"))

        // With every provider off, the saved choice stays as it is.
        for provider in model.instanceOrder { try model.updateProviderPreferences(provider) { $0.enabled = false } }
        XCTAssertEqual(model.effectiveModel, saved)

        // Turning its provider back on restores the saved choice.
        try model.updateProviderPreferences(.piCodex) { $0.enabled = true }
        XCTAssertEqual(model.effectiveModel.provider, .piCodex)
        try model.updateProviderPreferences(.openai) { $0.enabled = true }
        XCTAssertEqual(model.effectiveModel, saved)
    }

    func testTurningTheDefaultsProviderOffReopensANewThreadOnTheNextOne() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "provider-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let draft = Conversation(id: UUID(), title: "New thread", isDraft: true)
        let project = Project(id: UUID(), path: folder.path, title: "Project", conversations: [draft],
                              selectedConversation: draft.id)
        let saved = ModelSettings(provider: .openai, model: Provider.openai.defaultModel)
        try WorkspaceStore(root: root).save(Workspace(projects: [project], selectedProject: project.id, model: saved,
                                                      welcomeCompleted: true))
        let worker = OpeningWorker()
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.provider-settings-test",
                                   piAgentDirectory: root.appendingPathComponent("pi"),
                                   credentialExists: { $0 == Provider.anthropic.rawValue },
                                   readCredential: { _ in nil }, makeProcess: { _, _ in worker })
        XCTAssertNil(model.startupFailure)
        try model.addPiProvider(.anthropic)
        model.connect()
        XCTAssertEqual(worker.opened.last??.provider, .openai)

        try model.updateProviderPreferences(.openai) { $0.enabled = false }
        XCTAssertEqual(worker.opened.last, ModelSettings(provider: .anthropic, model: Provider.anthropic.defaultModel))
        XCTAssertEqual(model.workspace.model, saved)
        // Other changes to a provider leave the thread connected as it is.
        let opens = worker.opened.count
        try model.updateProviderPreferences(.anthropic) { $0.displayName = "Work" }
        XCTAssertEqual(worker.opened.count, opens)
    }

    func testEffortListsTheLevelsPiReportsForTheModel() throws {
        let catalog = try JSONDecoder().decode(PiEvent.self, from: Data(#"""
            {"type":"modelCatalog","models":{"anthropic":{"claude-sonnet-4-6":"Claude Sonnet 4.6"}},
             "thinkingLevels":{"anthropic":{"claude-sonnet-4-6":["minimal","low","medium","high","ultra","persistent"]}}}
            """#.utf8))
        let root = FileManager.default.temporaryDirectory.appending(path: "provider-settings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let draft = Conversation(id: UUID(), title: "New thread", isDraft: true)
        let project = Project(id: UUID(), path: folder.path, title: "Project", conversations: [draft],
                              selectedConversation: draft.id)
        let sonnet = ModelSettings(provider: .anthropic, model: "claude-sonnet-4-6")
        try WorkspaceStore(root: root).save(Workspace(projects: [project], selectedProject: project.id, model: sonnet,
                                                      welcomeCompleted: true))
        let worker = OpeningWorker()
        worker.catalog = catalog
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.provider-settings-test",
                                   piAgentDirectory: root.appendingPathComponent("pi"),
                                   credentialExists: { $0 == Provider.anthropic.rawValue },
                                   readCredential: { _ in nil }, makeProcess: { _, _ in worker })
        XCTAssertNil(model.startupFailure)
        // Every level until Pi reports the model's own, at Pi's default.
        XCTAssertEqual(model.effort(for: sonnet),
                       ModelEffort(levels: [.off, .minimal, .low, .medium, .high, .xhigh, .max],
                                   selected: .medium, defaultLevel: .medium))
        model.connect()

        XCTAssertEqual(model.effort(for: sonnet),
                       ModelEffort(levels: [.minimal, .low, .medium, .high], selected: .medium, defaultLevel: .medium))
        // A level the model lacks runs at the nearest one it offers, as Pi clamps it.
        var chosen = sonnet
        chosen.thinkingLevel = .off
        XCTAssertEqual(model.effort(for: chosen).selected, .minimal)
        chosen.thinkingLevel = .max
        XCTAssertEqual(model.effort(for: chosen).selected, .high)
        chosen.thinkingLevel = .persistent
        XCTAssertEqual(model.effort(for: chosen).selected, .medium)
        XCTAssertNil(try chosen.validated().thinkingLevel)
        XCTAssertEqual(model.effort(for: sonnet, defaultLevel: .commitMessageDefault).selected, .low)
        XCTAssertFalse(model.effort(for: ModelSettings(provider: .local, model: "llama")).isChoosable)
        // Off is a choice of its own now, no longer the same as choosing nothing.
        chosen.thinkingLevel = .off
        XCTAssertEqual(try chosen.validated().thinkingLevel, .off)

        // Choosing the level it already runs at saves nothing; another level is saved and reopens the thread.
        let scope = try XCTUnwrap(model.draftProjectScope)
        let opens = worker.opened.count
        XCTAssertTrue(model.chooseComposerThinkingLevel(.medium, in: scope))
        XCTAssertNil(model.conversation?.modelSelection)
        XCTAssertEqual(worker.opened.count, opens)
        XCTAssertTrue(model.chooseComposerThinkingLevel(.low, in: scope))
        XCTAssertEqual(model.conversation?.modelSelection?.thinkingLevel, .low)
        XCTAssertEqual(worker.opened.last??.thinkingLevel, .low)
    }

    private final class OpeningWorker: PiConnection {
        var onEvent: ((PiEvent) -> Void)?
        var onClose: (() -> Void)?
        var catalog: PiEvent?
        private(set) var opened: [ModelSettings?] = []

        func send(_ command: any Encodable) throws {
            guard let open = command as? OpenConversation else { return }
            opened.append(open.config)
            if let catalog { onEvent?(catalog) }
            onEvent?(.ready([]))
        }

        func close() {}
    }

    func testChatGPTHasOneEntry() throws {
        let (model, root) = try makeModel(Workspace(model: .chatGPT, welcomeCompleted: true))
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(Array(model.instanceOrder.prefix(3)), [.codex, .claude, .copilot])
        XCTAssertFalse(model.instanceOrder.contains(.piOpenAI))
        let agent = root.appendingPathComponent("pi")
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        let login = #"{"type":"oauth","access":"a","refresh":"r","expires":1}"#
        try Data(#"{"openai-codex":\#(login),"openai":\#(login),"anthropic":\#(login)}"#.utf8)
            .write(to: agent.appendingPathComponent("auth.json"))
        XCTAssertEqual(Set(model.piLogins.profiles().map(\.provider)), [.piCodex, .piOpenAI, .piAnthropic])

        // A saved sign-in joins the pickers once its provider is listed in Settings › Providers.
        XCTAssertFalse(model.defaultModelOptions(current: .chatGPT).contains { $0.settings.provider == .piAnthropic })
        try model.addPiProvider(.piAnthropic)
        let offered = Set(model.defaultModelOptions(current: .chatGPT).map(\.settings.provider))
        XCTAssertTrue(offered.contains(.piCodex))
        XCTAssertTrue(offered.contains(.piAnthropic))
        XCTAssertTrue(model.composerModelOptions().contains { $0.settings.provider == .piAnthropic })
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

    func testProjectPermissionsAreKeyedByNamedClaudeAndPiInstances() throws {
        let project = Project(id: UUID(), path: "/tmp", title: "Project")
        let named = Provider.claudeAccount(UUID())
        let pi = try XCTUnwrap(Provider.piSignIn("kimi-coding"))
        var workspace = Workspace(projects: [project], model: .chatGPT, welcomeCompleted: true,
                                  providers: [named.rawValue: .init(enabled: true, displayName: "Team Claude", homePath: "/tmp/claude")])
        workspace.piProviders = [pi.rawValue]
        let (model, root) = try makeModel(workspace)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(model.instanceOrder.contains(named))
        XCTAssertTrue(model.instanceOrder.contains(pi))
        try model.updateToolPermission(.supervised, for: named, inProject: project.id)
        try model.updateToolPermission(.autoAcceptEdits, for: pi, inProject: project.id)
        XCTAssertThrowsError(try model.updateToolPermission(.auto, for: pi, inProject: project.id))
        let saved = try JSONDecoder().decode(Workspace.self,
            from: Data(contentsOf: root.appendingPathComponent(WorkspaceStore.indexName)))
        XCTAssertEqual(saved.projects[0].toolPermissions, [named.rawValue: .supervised, pi.rawValue: .autoAcceptEdits])
        XCTAssertEqual(saved.resolvePermission(for: .claude, in: saved.projects[0]), .init(mode: .auto, source: .provider))
        XCTAssertEqual(saved.resolvePermission(for: named, in: saved.projects[0]), .init(mode: .supervised, source: .project))
        XCTAssertEqual(saved.resolvePermission(for: pi, in: saved.projects[0]), .init(mode: .autoAcceptEdits, source: .project))
    }

    func testLegacyProjectPermissionsMigrateOnLoadAndWhenRestoringTheBackup() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "permissions-migration-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try WorkspaceStore(root: root)
        let index = root.appendingPathComponent(WorkspaceStore.indexName)
        let legacy = Data("""
        {"model": {}, "defaultToolPermission": "supervised", "providers": {"codex": {"toolPermission": "auto"}},
         "projects": [
           {"id": "\(UUID())", "path": "/a", "title": "Implicit", "allowEdits": false, "conversations": []},
           {"id": "\(UUID())", "path": "/b", "title": "Full", "permission": "shellAndEdits", "conversations": []},
           {"id": "\(UUID())", "path": "/c", "title": "Supervised", "supervisedTools": true, "conversations": []}
         ]}
        """.utf8)
        try legacy.write(to: index, options: .atomic)

        func assertMigrated(_ workspace: Workspace) {
            let projects = workspace.projects
            XCTAssertNil(workspace.defaultToolPermission)
            XCTAssertEqual(workspace.basePermission(for: .opencode), .supervised)
            XCTAssertEqual(workspace.basePermission(for: .codex), .auto)
            XCTAssertNil(projects[0].toolPermissions)
            XCTAssertEqual(projects[1].permissionOverride(for: .opencode), .fullAccess)
            XCTAssertEqual(projects[2].permissionOverride(for: .opencode), .supervised)
            XCTAssertTrue(projects.allSatisfy { $0.permissionOverride(for: .codex) == nil })
            XCTAssertTrue(projects.allSatisfy { $0.permission == nil && $0.supervisedTools == nil })
        }

        var migrated = try store.load()
        assertMigrated(migrated)
        XCTAssertEqual(try Data(contentsOf: index), legacy, "Opening the workspace defers writing until the next save.")
        migrated.projects[1].setPermissionOverride(nil, for: .opencode)
        try store.save(migrated)
        let reloaded = try store.load()
        XCTAssertEqual(reloaded.resolvePermission(for: .opencode, in: reloaded.projects[1]),
                       .init(mode: .supervised, source: .provider))

        try Data("invalid".utf8).write(to: index, options: .atomic)
        assertMigrated(try store.load(restoringPrevious: true))
    }

    func testLegacyFullAccessMatchingTheBaseFollowsLaterBaseChanges() throws {
        var project = Project(id: UUID(), path: "/tmp", title: "Project")
        project.permission = .fullAccess
        let (model, root) = try makeModel(Workspace(projects: [project]))
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(model.projects[0].permissionOverride(for: .opencode))
        XCTAssertEqual(model.projects[0].permissionOverride(for: .codex), .fullAccess)
        try model.updateProviderPreferences(.opencode) { $0.toolPermission = .supervised }
        XCTAssertEqual(model.workspace.resolvePermission(for: .opencode, in: model.projects[0]),
                       .init(mode: .supervised, source: .provider))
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

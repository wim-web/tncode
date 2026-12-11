import UniformTypeIdentifiers
import XCTest
@testable import tncode

/// Codex, Claude and GitHub Copilot run on their own program through agent-worker.mjs, as T3 Code runs them.
@MainActor
final class AgentProviderTests: XCTestCase {
    func testProviderSetupTargetsTheSelectedClaudeAccount() throws {
        let fixture = try AgentFixture(model: #"{"provider":"claude","model":"claude-opus-5-5"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.terminate() }
        let work = try model.addAccount(of: .claude, name: "Work Claude", homePath: "")

        model.openSettings(.model, provider: work)

        XCTAssertEqual(model.settingsRequest?.page, .model)
        XCTAssertEqual(model.settingsRequest?.destination.provider, work)
        XCTAssertEqual(model.effectiveModel.provider, .claude)
    }

    func testClaudeAccountsKeepSeparateStatusAndOpenTheThreadOnTheSelectedAccount() throws {
        let fixture = try AgentFixture(model: #"{"provider":"claude","model":"claude-opus-5-5"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let folder = fixture.root.resolvingSymlinksInPath()
        let workHome = folder.appending(path: "work").path
        let main = try model.addAccount(of: .claude, name: "Personal Claude", homePath: "")
        let mainHome = try XCTUnwrap(model.workspace.preferences(for: main).homePath)
        XCTAssertTrue(mainHome.hasPrefix(folder.appending(path: "claude-accounts").path + "/"))
        let work = try model.addAccount(of: .claude, name: "Work Claude", homePath: workHome)
        XCTAssertThrowsError(try model.addAccount(of: .claude, name: "Duplicate", homePath: workHome + "/."))
        try model.updateProviderPreferences(main) { $0.toolPermission = .auto }
        try model.updateProviderPreferences(work) { $0.toolPermission = .autoAcceptEdits }

        fixture.worker.emit(.statusDone)
        let request = try XCTUnwrap(fixture.worker.commands.first as? AgentProbeRequest)
        XCTAssertEqual(request.agents.filter { $0.provider.isNamedClaudeAccount }.map(\.home), [mainHome, workHome])
        let opus = Provider.claude.defaultModel
        for provider in [main, work] {
            let status = """
            {"type":"agentStatus","provider":"\(provider.rawValue)","installed":true,"auth":"authenticated",
             "supportsLimits":true,"executablePath":"/opt/bin/claude","signInUnsetEnv":["ANTHROPIC_API_KEY"],
             "models":[{"id":"\(opus)","name":"Opus"}]}
            """
            fixture.worker.emit(try JSONDecoder().decode(PiEvent.self, from: Data(status.utf8)))
        }
        fixture.worker.emit(.statusDone)
        XCTAssertEqual(model.limitsProviders, [main, work])
        XCTAssertEqual(model.accountSignInCommand(for: work),
                       "/usr/bin/env -u ANTHROPIC_API_KEY 'CLAUDE_CONFIG_DIR=\(workHome)' '/opt/bin/claude' auth login")

        model.connect()
        fixture.worker.emit(.ready([]))
        let scope = try XCTUnwrap(model.draftProjectScope)
        let accounts = model.composerModelProviders()
        XCTAssertEqual(accounts.filter { $0.provider.isNamedClaudeAccount }.map(\.title), ["Personal Claude", "Work Claude"])
        let workModel = try XCTUnwrap(accounts.first { $0.provider == work }?.options.first)
        XCTAssertTrue(model.chooseComposerModel(workModel, in: scope))
        let open = try XCTUnwrap(fixture.worker.commands.first as? OpenConversation)
        XCTAssertEqual(open.config?.provider, work)
        XCTAssertEqual(open.toolPermission, .autoAcceptEdits)
        XCTAssertEqual(open.runtime?.home, workHome)
        XCTAssertEqual(open.runtime?.idleCompaction, IdleCompactionMode.standard.rawValue)
        fixture.worker.emit(.ready([]))
        model.draft = "Hello Claude"
        model.send()
        XCTAssertEqual(model.conversation?.historyModel?.provider, work)
        // T3 Code's provider switch: a started thread may move to another account or agent.
        XCTAssertNil(model.composerModelOptions().first { $0.settings.provider == main }?.unavailableReason)
        XCTAssertThrowsError(try model.removeAccount(work))
        try model.removeAccount(main)

        let index = fixture.root.appending(path: WorkspaceStore.indexName)
        let saved = try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: index))
        XCTAssertEqual(saved.activeProject?.conversations.first?.historyModel?.provider, work)
        XCTAssertEqual(saved.namedClaudeAccounts, [work])
        XCTAssertEqual(saved.preferences(for: work).homePath, workHome)
        XCTAssertEqual(saved.preferences(for: work).toolPermission, .autoAcceptEdits)
        XCTAssertNil(saved.preferences(for: .claude).toolPermission)
        XCTAssertEqual(saved.model.provider, .claude)
    }

    func testCodexAccountsRunOnCodexWithAHomeOfTheirOwn() throws {
        let fixture = try AgentFixture(model: #"{"provider":"codex","model":"gpt-6.2-sol"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let folder = fixture.root.resolvingSymlinksInPath()
        let work = try model.addAccount(of: .codex, name: "Work Codex", homePath: "")
        let workHome = try XCTUnwrap(model.workspace.preferences(for: work).homePath)
        XCTAssertTrue(workHome.hasPrefix(folder.appending(path: "codex-accounts").path + "/"))
        // Codex refuses a CODEX_HOME that does not exist, so adding the account makes the folder.
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: workHome, isDirectory: &isDirectory) && isDirectory.boolValue)
        XCTAssertThrowsError(try model.addAccount(of: .codex, name: "Duplicate", homePath: workHome + "/."))
        let spare = try model.addAccount(of: .codex, name: "Spare Codex", homePath: folder.appending(path: "spare").path)

        XCTAssertEqual(Provider(rawValue: work.rawValue), work)
        XCTAssertEqual(ToolPermission.offered(by: work), ToolPermission.allCases)
        XCTAssertEqual(model.workspace.basePermission(for: work), .auto)
        XCTAssertTrue(work.isCodex && work.isAgent && work.supportsPlanMode && !work.isClaude)
        XCTAssertEqual([work.agentDriverID, work.label, work.defaultModel],
                       [Provider.codex.agentDriverID, Provider.codex.label, Provider.codex.defaultModel])
        XCTAssertEqual(work.logo, .openAI)
        XCTAssertEqual(model.workspace.agentProviders, [.codex, spare, work, .claude, .copilot, .opencode])

        fixture.worker.emit(.statusDone)
        let request = try XCTUnwrap(fixture.worker.commands.first as? AgentProbeRequest)
        XCTAssertEqual(request.agents.first { $0.provider == work }?.home, workHome)
        let status = """
        {"type":"agentStatus","provider":"\(work.rawValue)","installed":true,"auth":"authenticated",
         "executablePath":"/opt/bin/codex","models":[{"id":"gpt-6.2-sol","name":"GPT"}]}
        """
        fixture.worker.emit(try JSONDecoder().decode(PiEvent.self, from: Data(status.utf8)))
        fixture.worker.emit(.statusDone)
        XCTAssertEqual(model.accountSignInCommand(for: work), "/usr/bin/env 'CODEX_HOME=\(workHome)' '/opt/bin/codex' login")
        XCTAssertNil(model.accountSignInCommand(for: .codex))

        model.connect()
        fixture.worker.emit(.ready([]))
        let scope = try XCTUnwrap(model.draftProjectScope)
        let workModel = try XCTUnwrap(model.composerModelProviders().first { $0.provider == work }?.options.first)
        XCTAssertTrue(model.chooseComposerModel(workModel, in: scope))
        let open = try XCTUnwrap(fixture.worker.commands.first as? OpenConversation)
        XCTAssertEqual(open.config?.provider, work)
        XCTAssertEqual(open.runtime?.home, workHome)
        XCTAssertNil(open.runtime?.idleCompaction)

        try model.removeAccount(spare)
        XCTAssertEqual(model.workspace.namedAccounts(of: .codex), [work])
        XCTAssertEqual(model.workspace.namedAccounts(of: .claude), [])
    }

    func testAgentThreadsOpenOnTheAgentWorkerWithTheirRuntimeAndNeedNoKey() throws {
        let fixture = try AgentFixture(model: #"{"provider": "codex", "model": "gpt-6.2-sol", "thinkingLevel": "high"}"#,
                                       providers: #"{"codex": {"binaryPath": "/opt/bin/codex", "launchArgs": "-c a=1", "homePath": "~/.codex-work"}}"#)
        defer { fixture.cleanUp() }
        let model = fixture.open()
        XCTAssertNil(model.startupFailure.map { "\($0)" })
        XCTAssertNotNil(model.conversation)
        model.connect()

        XCTAssertEqual(fixture.started.map(\.script), ["agent-worker.mjs"])
        XCTAssertEqual(fixture.started.first?.cwd, fixture.root.path)
        let open = try XCTUnwrap(fixture.worker.commands.compactMap { $0 as? OpenConversation }.first)
        XCTAssertEqual(open.config?.provider, .codex)
        XCTAssertEqual(open.config?.model, "gpt-6.2-sol")
        XCTAssertEqual(open.config?.thinkingLevel, .high)
        XCTAssertEqual(open.toolPermission, .auto)
        XCTAssertEqual(open.runtime, AgentRuntime(binaryPath: "/opt/bin/codex", launchArgs: "-c a=1", home: "~/.codex-work"))

        // The agent signs in with its own CLI: sending reads no key.
        fixture.worker.emit(.ready([]))
        model.draft = "Hello Codex"
        model.send()
        XCTAssertNil(model.error)
        XCTAssertEqual(fixture.worker.commands.compactMap { $0 as? SendPrompt }.map(\.text), ["Hello Codex"])
        XCTAssertEqual(fixture.keyReads, 0)
    }

    func testOpenCodeStartsOffAndReachesItsServerWithThePasswordFromKeychain() throws {
        let fixture = try AgentFixture(model: #"{"provider": "codex", "model": "gpt-6.2-sol"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        // As in T3 Code, OpenCode starts off, and its switch is no customization to reset.
        XCTAssertFalse(model.workspace.preferences(for: .opencode).isEnabled)
        XCTAssertFalse(model.workspace.preferences(for: .opencode).isCustomized)
        XCTAssertTrue(model.workspace.preferences(for: .codex).isEnabled)
        func saved() throws -> ProviderPreferences? {
            try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: fixture.root.appendingPathComponent("workspace.json")))
                .providers?["opencode"]
        }

        fixture.secrets[AgentRuntime.serverPasswordAccount(.opencode)] = "server-secret"
        try model.updateProviderPreferences(.opencode) { $0.enabled = true }
        XCTAssertEqual(try saved(), ProviderPreferences(enabled: true))
        let probe = try XCTUnwrap(fixture.probes.last)
        let spawned = try XCTUnwrap(probe.request.agents.first { $0.provider == .opencode })
        // Without a Server URL, tncode starts the server itself and reads no password.
        XCTAssertNil(spawned.serverUrl)
        XCTAssertNil(spawned.serverPassword)
        XCTAssertEqual(fixture.keyReads, 0)

        // A changed runtime is checked again once the running check ends.
        try model.updateProviderPreferences(.opencode) { $0.serverUrl = " http://127.0.0.1:4096 " }
        probe.worker.onClose?()
        XCTAssertEqual(fixture.probes.count, 2)
        let attached = try XCTUnwrap(fixture.probes.last?.request.agents.first { $0.provider == .opencode })
        XCTAssertEqual(attached.serverUrl, "http://127.0.0.1:4096")
        XCTAssertEqual(attached.serverPassword, "server-secret")
        XCTAssertNil(attached.launchArgs)

        // A reset keeps the switch; turning it off again saves nothing.
        XCTAssertTrue(model.workspace.preferences(for: .opencode).isCustomized)
        try model.updateProviderPreferences(.opencode) { $0 = $0.withoutCustomizations }
        XCTAssertEqual(try saved(), ProviderPreferences(enabled: true))
        try model.updateProviderPreferences(.opencode) { $0.enabled = false }
        XCTAssertNil(try saved())
        XCTAssertEqual(Provider.opencode.logo, .openCode)
        XCTAssertEqual(Provider.opencode.label, "OpenCode")
    }

    func testStatusCheckFillsProviderStatusAndThePickers() throws {
        let fixture = try AgentFixture(model: #"{"provider": "codex", "model": "gpt-6.2-sol"}"#,
                                       providers: #"{"copilot": {"enabled": false}}"#)
        defer { fixture.cleanUp() }
        let model = fixture.open()
        XCTAssertEqual(model.providerStatus(.codex).headline, String(localized: "Checking provider status"))

        model.checkAgents()
        XCTAssertEqual(fixture.started.map(\.script), ["agent-status.mjs"])
        let request = try XCTUnwrap(fixture.worker.commands.first as? AgentProbeRequest)
        // A provider turned off in Settings is not checked.
        XCTAssertEqual(request.agents.map(\.provider), [.codex, .claude])

        fixture.worker.emit(.agentStatus(AgentStatus(
            provider: .codex, installed: true, version: "0.172.0", auth: .authenticated, authLabel: "ChatGPT Pro",
            models: [.init(id: "gpt-6.2-sol", name: "GPT-6.2 Sol", efforts: ["low", "high", "ultra", "brutal"], isDefault: true),
                     .init(id: "gpt-6-luna", name: "GPT-6 Luna")])))
        fixture.worker.emit(.agentStatus(AgentStatus(provider: .claude, installed: false, auth: .unknown, models: [],
                                                     error: "Claude Agent CLI (`claude`) was not found on PATH.")))
        fixture.worker.emit(.statusDone)
        XCTAssertTrue(fixture.worker.closed)

        XCTAssertEqual(model.providerStatus(.codex),
                       ProviderInstanceStatus(key: .ready, headline: String(localized: "Authenticated · ChatGPT Pro"), detail: nil))
        XCTAssertEqual(model.providerStatus(.claude).key, .error)
        XCTAssertEqual(model.providerStatus(.claude).detail, "Claude Agent CLI (`claude`) was not found on PATH.")

        let codex = model.composerModelOptions().filter { $0.settings.provider == .codex }
        XCTAssertEqual(codex.map(\.settings.model), ["gpt-6.2-sol", "gpt-6-luna"])
        XCTAssertEqual(codex.map(\.name), ["GPT-6.2 Sol", "GPT-6 Luna"])
        XCTAssertTrue(codex.allSatisfy { $0.unavailableReason == nil })
        // Efforts tncode has no name for are left out, and a model listed without efforts has none.
        XCTAssertEqual(model.effort(for: ModelSettings(provider: .codex, model: "gpt-6.2-sol")).levels, [.low, .high, .ultra])
        XCTAssertFalse(model.effort(for: ModelSettings(provider: .codex, model: "gpt-6-luna")).isChoosable)
        // Claude was not found, so the pickers do not offer it.
        XCTAssertFalse(model.composerModelOptions().contains { $0.settings.provider == .claude })
        XCTAssertNotNil(model.agentUnavailableReason(.claude))
    }

    func testCodexOffersAndSendsPersistentWhenTheModelListsIt() throws {
        let fixture = try AgentFixture(model: #"{"provider":"codex","model":"gpt-6.3-astra"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        model.checkAgents()
        fixture.worker.emit(.agentStatus(AgentStatus(
            provider: .codex, installed: true, auth: .authenticated,
            models: [.init(id: "gpt-6.3-astra", name: "GPT-6.3 Astra", efforts: ["high", "ultra", "persistent"],
                           defaultEffort: "high"),
                     .init(id: "gpt-6.2-sol", name: "GPT-6.2 Sol", efforts: ["high", "ultra"], defaultEffort: "high")])))
        fixture.worker.emit(.statusDone)

        XCTAssertEqual(model.effort(for: model.effectiveModel).levels.map(\.label), ["High", "Ultra", "Persistent"])
        XCTAssertEqual(model.effort(for: model.effectiveModel).selected, .high)
        let stale = ModelSettings(provider: .codex, model: "gpt-6.2-sol", thinkingLevel: .persistent)
        XCTAssertEqual(model.effort(for: stale).levels, [.high, .ultra])
        XCTAssertEqual(model.effort(for: stale).selected, .high)
        XCTAssertEqual(ModelSettings.ThinkingLevel.max.clamped(to: [.high, .persistent]), .high)
        model.connect()
        fixture.worker.emit(.ready([]))
        let scope = try XCTUnwrap(model.draftProjectScope)
        XCTAssertTrue(model.chooseComposerThinkingLevel(.persistent, in: scope))
        XCTAssertEqual(model.conversation?.modelSelection?.thinkingLevel, .persistent)
        XCTAssertEqual(model.effort(for: model.effectiveModel).selected, .persistent)
        let reopened = try XCTUnwrap(fixture.worker.commands.compactMap { $0 as? OpenConversation }.last)
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reopened.config)) as? [String: Any]
        XCTAssertEqual(sent?["thinkingLevel"] as? String, "persistent")
    }

    func testSavedAutomaticReviewOpensOpenCodeAsSupervised() throws {
        let fixture = try AgentFixture(model: #"{"provider":"opencode","model":"opencode/big-pickle"}"#,
                                       providers: #"{"opencode":{"enabled":true}}"#)
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        model.connect()

        let configuration = try XCTUnwrap(fixture.worker.commands.compactMap { $0 as? OpenConversation }.last)
        XCTAssertEqual(configuration.config?.provider, .opencode)
        XCTAssertEqual(configuration.toolPermission, .supervised)
        XCTAssertEqual(model.project?.permissionOverride(for: .opencode), .supervised)
        XCTAssertEqual(model.project?.permissionOverride(for: .codex), .auto)
    }

    func testProjectProviderPermissionsFollowTheSelectedProjectAndLatestBase() throws {
        let fixture = try AgentFixture(model: #"{"provider":"opencode","model":"opencode/big-pickle"}"#,
                                       providers: #"{"opencode":{"enabled":true},"codex":{"customModels":["gpt-6.2-sol"]}}"#,
                                       legacyPermission: nil)
        defer { fixture.cleanUp() }
        let firstProject: UUID
        let secondProject: UUID

        func assertOpen(_ model: WorkspaceModel, mode: ToolPermission, source: ToolPermissionResolution.Source,
                        file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(model.composerPermission, .init(mode: mode, source: source), file: file, line: line)
            XCTAssertEqual((fixture.worker.commands.first as? OpenConversation)?.toolPermission, mode, file: file, line: line)
            fixture.worker.emit(.ready([]))
        }

        do {
            let model = fixture.open()
            model.connect()
            firstProject = try XCTUnwrap(model.project?.id)
            assertOpen(model, mode: .fullAccess, source: .provider)
            model.openComposerPermissionSettings()
            XCTAssertEqual(model.settingsRequest?.page, .model)
            XCTAssertEqual(model.settingsRequest?.destination.anchor, .basePermission)
            XCTAssertEqual(model.settingsRequest?.destination.provider, .opencode)
            model.settingsRequest = nil

            try model.updateToolPermission(.supervised, for: .opencode, inProject: firstProject)
            assertOpen(model, mode: .supervised, source: .project)
            model.openComposerPermissionSettings()
            XCTAssertEqual(model.settingsRequest?.page, .threads)
            XCTAssertEqual(model.settingsRequest?.destination.anchor, .projectPermissions)
            XCTAssertEqual(model.settingsRequest?.destination.provider, .opencode)
            XCTAssertEqual(model.settingsRequest?.projectID, firstProject)
            model.settingsRequest = nil

            let playground = fixture.root.appending(path: "playground")
            try FileManager.default.createDirectory(at: playground, withIntermediateDirectories: true)
            try model.openProject(playground)
            secondProject = try XCTUnwrap(model.project?.id)
            assertOpen(model, mode: .fullAccess, source: .provider)

            model.selectProject(firstProject)
            assertOpen(model, mode: .supervised, source: .project)
            let scope = try XCTUnwrap(model.draftProjectScope)
            let codex = try XCTUnwrap(model.composerModelOptions().first { $0.settings.provider == .codex })
            XCTAssertTrue(model.chooseComposerModel(codex, in: scope))
            assertOpen(model, mode: .auto, source: .provider)
            let openCode = try XCTUnwrap(model.composerModelOptions().first { $0.settings.provider == .opencode })
            XCTAssertTrue(model.chooseComposerModel(openCode, in: scope))
            assertOpen(model, mode: .supervised, source: .project)
            XCTAssertTrue(model.terminate())
        }

        do {
            let model = fixture.open()
            XCTAssertNil(model.startupFailure)
            XCTAssertEqual(model.project?.id, firstProject)
            model.connect()
            assertOpen(model, mode: .supervised, source: .project)
            try model.updateProviderPreferences(.opencode) { $0.toolPermission = .autoAcceptEdits }
            XCTAssertEqual(model.composerPermission, .init(mode: .supervised, source: .project))
            try model.updateToolPermission(nil, for: .opencode, inProject: firstProject)
            assertOpen(model, mode: .autoAcceptEdits, source: .provider)
            XCTAssertNil(model.project?.toolPermissions)
            model.selectProject(secondProject)
            assertOpen(model, mode: .autoAcceptEdits, source: .provider)
            XCTAssertTrue(model.terminate())
        }

        let reloaded = fixture.open()
        XCTAssertNil(reloaded.startupFailure)
        XCTAssertEqual(reloaded.workspace.basePermission(for: .opencode), .autoAcceptEdits)
        XCTAssertEqual(reloaded.workspace.basePermission(for: .codex), .auto)
        XCTAssertTrue(reloaded.projects.allSatisfy { $0.toolPermissions == nil })
        XCTAssertTrue(reloaded.terminate())
    }

    func testPermissionChangeAppliesBeforeTheNextQueuedTurn() throws {
        let fixture = try AgentFixture(model: #"{"provider":"codex","model":"gpt-6.2-sol"}"#, providers: "{}", legacyPermission: nil)
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        model.connect()
        let first = fixture.worker
        first.emit(.ready([]))
        let prompt = try startTurn("First message", in: model, worker: first)
        model.draft = "Queued message"
        model.queueDraft()

        try model.updateProviderPreferences(.codex) { $0.toolPermission = .supervised }
        XCTAssertFalse(first.closed)
        XCTAssertEqual(model.currentThreadPermission, .auto)
        let history = [ChatMessage(id: "first", role: .user, text: prompt.text)]
        first.emit(.finished(turnID: prompt.turnID, history, error: nil))
        let next = fixture.worker
        XCTAssertTrue(first.closed)
        XCTAssertEqual((next.commands.first as? OpenConversation)?.toolPermission, .supervised)
        XCTAssertEqual(model.currentThreadPermission, .supervised)
        next.emit(.ready(history))
        XCTAssertEqual(first.commands.compactMap { $0 as? SendPrompt }.map(\.text), ["First message"])
        XCTAssertEqual(next.commands.compactMap { $0 as? SendPrompt }.map(\.text), ["Queued message"])
    }

    func testNativeSideChatReopensWithCurrentPermissionBeforeSending() throws {
        let fixture = try AgentFixture(model: #"{"provider":"codex","model":"gpt-6.2-sol"}"#, providers: "{}", legacyPermission: nil)
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.terminate() }
        model.connect()
        let history = [ChatMessage(id: "parent", role: .user, text: "Parent question")]
        fixture.worker.emit(.ready(history))
        let parent = try XCTUnwrap(model.conversation?.id)
        model.startSideChat(in: parent)
        let scope = try XCTUnwrap(model.sideChatToOpen?.scope)
        let old = fixture.worker
        XCTAssertEqual((old.commands.first as? OpenConversation)?.toolPermission, .auto)
        old.emit(.ready([]))

        try model.updateProviderPreferences(.codex) { $0.toolPermission = .supervised }
        fixture.worker.emit(.ready(history))
        model.editSideChat("Child question", in: scope)
        model.sendSideChat(scope)
        XCTAssertTrue(old.closed)
        XCTAssertTrue(old.commands.compactMap { $0 as? SendPrompt }.isEmpty)
        let current = fixture.worker
        XCTAssertEqual((current.commands.first as? OpenConversation)?.toolPermission, .supervised)
        current.emit(.ready([]))
        XCTAssertEqual(current.commands.compactMap { $0 as? SendPrompt }.map(\.text), ["Child question"])
        XCTAssertEqual(fixture.keyReads, 0)
    }

    func testSideChatSendsMultilineDraftWithItsOwnFiles() async throws {
        let fixture = try AgentFixture(model: #"{"provider":"codex","model":"gpt-6.2-sol"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.terminate() }
        model.connect()
        let parent = fixture.worker
        parent.emit(.ready([ChatMessage(id: "parent", role: .user, text: "Parent question")]))
        let parentID = try XCTUnwrap(model.conversation?.id)
        let parentTarget = model.attachmentTarget(for: parentID)
        model.editDraft("Parent draft", in: parentID)
        XCTAssertTrue(model.attach([.pastedText("Parent attachment")], to: parentTarget))
        let parentAttachments = model.composerAttachments

        model.startSideChat(in: parentID)
        let scope = try XCTUnwrap(model.sideChatToOpen?.scope)
        let worker = fixture.worker
        worker.emit(.ready([], supportsImages: true))
        model.error = "Parent status"
        let target = try XCTUnwrap(model.sideChatAttachmentTarget(scope))
        let draft = "First line\n\n日本語 on the second line"
        model.editSideChat(draft, in: scope)
        XCTAssertFalse(model.attach([.image(Data([1, 2, 3]), .png)], to: target))
        XCTAssertNotNil(model.sideChatSession(scope)?.error)
        XCTAssertEqual(model.error, "Parent status")

        let image = try makeAttachmentImage(width: 12, height: 8, type: .png)
        XCTAssertTrue(model.attach([.image(image, .png)], to: target))
        let file = fixture.root.appending(path: "child.txt")
        try Data("Child attachment".utf8).write(to: file)
        let provider = NSItemProvider()
        let fileData = file.dataRepresentation
        provider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { loaded in
            loaded(fileData, nil)
            return nil
        }
        model.pasteAttachments([provider], to: target)
        XCTAssertFalse(model.canSendSideChat(scope))
        model.sendSideChat(scope)
        XCTAssertTrue(worker.commands.compactMap { $0 as? SendPrompt }.isEmpty)
        let deadline = Date.now.addingTimeInterval(5)
        while !model.canSendSideChat(scope), Date.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        model.sendSideChat(scope)

        let sent = try XCTUnwrap(worker.commands.compactMap { $0 as? SendPrompt }.first)
        XCTAssertEqual(sent.text, draft)
        XCTAssertEqual(sent.attachments?.map(\.name), ["Pasted Image.png", "child.txt"])
        XCTAssertEqual(sent.attachments?.first?.payload?.data, image)
        XCTAssertEqual(sent.attachments?.last?.payload?.text, "Child attachment")
        XCTAssertTrue(parent.commands.compactMap { $0 as? SendPrompt }.isEmpty)
        XCTAssertEqual(model.draft, "Parent draft")
        XCTAssertEqual(model.composerAttachments, parentAttachments)
        XCTAssertEqual(model.error, "Parent status")

        let history = [ChatMessage(id: "child", role: .user, text: draft, submissionID: sent.submissionID)]
        worker.emit(.finished(turnID: sent.turnID, history, error: nil))
        XCTAssertFalse(model.attach([.pastedText("Late file")], to: target))
        XCTAssertEqual(model.sideChat(scope)?.prompt, "")
        XCTAssertNil(model.sideChat(scope)?.attachments)
    }

    func testSideChatModelAndOptionsReopenOnlyTheChildWithItsHistory() throws {
        let fixture = try AgentFixture(model: #"{"provider":"codex","model":"gpt-6.2-sol"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.terminate() }
        model.checkAgents()
        let catalog = #"""
        {"provider":"codex","installed":true,"auth":"authenticated","models":[
          {"id":"gpt-6.2-sol","name":"GPT-6.2 Sol"},
          {"id":"gpt-6.2-astra","name":"GPT-6.2 Astra","efforts":["low","high"],"defaultEffort":"low",
           "options":[{"id":"fastMode","label":"Fast Mode","type":"boolean"}]}]}
        """#
        fixture.worker.emit(.agentStatus(try JSONDecoder().decode(AgentStatus.self, from: Data(catalog.utf8))))
        fixture.worker.emit(.statusDone)
        model.connect()
        let parent = fixture.worker
        parent.emit(.ready([ChatMessage(id: "parent", role: .user, text: "Parent question")]))
        let parentID = try XCTUnwrap(model.conversation?.id)
        let parentModel = model.effectiveModel
        let lastPickedModel = model.workspace.lastPickedModel
        model.startSideChat(in: parentID)
        let scope = try XCTUnwrap(model.sideChatToOpen?.scope)
        let firstChild = fixture.worker
        let firstOpen = try XCTUnwrap(firstChild.commands.first as? OpenConversation)
        firstChild.emit(.ready([]))
        model.editSideChat("Child question", in: scope)
        model.sendSideChat(scope)
        let sent = try XCTUnwrap(firstChild.commands.compactMap { $0 as? SendPrompt }.first)
        let option = try XCTUnwrap(model.sideChatModelProviders(scope).flatMap(\.options)
            .first { $0.settings.model == "gpt-6.2-astra" })
        XCTAssertFalse(model.chooseSideChatModel(option, in: scope))
        let history = [ChatMessage(id: "child", role: .user, text: sent.text, submissionID: sent.submissionID)]
        firstChild.emit(.finished(turnID: sent.turnID, history, error: nil))
        model.editSideChat("Child follow-up", in: scope)

        XCTAssertTrue(model.chooseSideChatModel(option, in: scope))
        XCTAssertTrue(firstChild.closed)
        let newModel = fixture.worker
        newModel.emit(.ready(history))
        XCTAssertTrue(model.chooseSideChatThinkingLevel(.high, in: scope))
        fixture.worker.emit(.ready(history))
        XCTAssertTrue(model.chooseSideChatModelOption("fastMode", .flag(true), in: scope))
        let finalChild = fixture.worker
        let reopened = try XCTUnwrap(finalChild.commands.first as? OpenConversation)
        XCTAssertEqual(reopened.config?.model, "gpt-6.2-astra")
        XCTAssertEqual(reopened.config?.thinkingLevel, .high)
        XCTAssertEqual(reopened.config?.options, ["fastMode": .flag(true)])
        XCTAssertEqual(reopened.sessionDir, firstOpen.sessionDir)
        XCTAssertEqual(reopened.sideChatSource, firstOpen.sideChatSource)
        XCTAssertEqual(reopened.toolPermission, firstOpen.toolPermission)
        XCTAssertTrue(reopened.requireHistory)
        finalChild.emit(.ready(history))
        XCTAssertEqual(model.sideChatSession(scope)?.messages, history)
        XCTAssertEqual(model.sideChat(scope)?.draft, "Child follow-up")

        model.closeSideChat(scope)
        model.openSideChat(scope)
        XCTAssertEqual(fixture.worker.commands.first as? OpenConversation, reopened)
        XCTAssertFalse(parent.closed)
        XCTAssertEqual(model.effectiveModel, parentModel)
        XCTAssertEqual(model.workspace.lastPickedModel, lastPickedModel)
        XCTAssertNil(model.conversation?.modelSelection)
    }

    func testSideChatCannotExceedItsRunningParentsPermission() throws {
        let fixture = try AgentFixture(model: #"{"provider":"opencode","model":"opencode/big-pickle"}"#,
                                       providers: #"{"opencode":{"enabled":true}}"#)
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.terminate() }
        model.connect()
        let parent = fixture.worker
        parent.emit(.ready([ChatMessage(id: "parent", role: .user, text: "Parent question")]))
        _ = try startTurn("Another question", in: model, worker: parent)
        try model.updateToolPermission(nil, for: .opencode, inProject: try XCTUnwrap(model.project?.id))

        model.startSideChat(in: try XCTUnwrap(model.conversation?.id))
        XCTAssertFalse(parent.closed)
        XCTAssertEqual(model.currentThreadPermission, .supervised)
        XCTAssertEqual((fixture.worker.commands.first as? OpenConversation)?.toolPermission, .supervised)
    }

    func testSavedCopilotModelOptionsKeepTheAgentAndDropThePermissionOverride() throws {
        let fixture = try AgentFixture(
            model: #"{"provider":"copilot","model":"auto","options":{"allow_all":"on","agent":"reviewer"}}"#,
            providers: "{}"
        )
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        model.connect()

        let configuration = try XCTUnwrap(fixture.worker.commands.compactMap { $0 as? OpenConversation }.last)
        XCTAssertEqual(configuration.config?.provider, .copilot)
        XCTAssertEqual(configuration.config?.options, ["agent": .choice("reviewer")])
        XCTAssertEqual(configuration.toolPermission, .auto)
    }

    func testNativeSubscriptionIsEligibleForSidebarLimitsWithPiTurnedOff() throws {
        let fixture = try AgentFixture(model: #"{"provider":"codex","model":"gpt-6.2-sol"}"#,
                                       providers: #"{"pi:openai-codex":{"enabled":false},"pi:anthropic":{"enabled":false},"pi:github-copilot":{"enabled":false}}"#)
        defer { fixture.cleanUp() }
        var clock = Date()
        let model = fixture.open(now: { clock })
        model.checkAgents()
        fixture.worker.emit(.agentStatus(.init(provider: .codex, installed: true, auth: .unauthenticated, models: [])))
        fixture.worker.emit(.statusDone)
        model.refreshProviderLimits(automatic: true)
        XCTAssertEqual(fixture.started.count, 1)
        XCTAssertTrue(model.limitsProviders.isEmpty)
        clock = clock.addingTimeInterval(ProviderLimitsStore.agentRecheckInterval)
        model.refreshProviderLimits(automatic: true)
        XCTAssertEqual(fixture.started.count, 2)
        let status = #"{"type":"agentStatus","provider":"codex","installed":true,"auth":"authenticated","supportsLimits":true,"models":[]}"#
        fixture.worker.emit(try JSONDecoder().decode(PiEvent.self, from: Data(status.utf8)))
        fixture.worker.emit(.statusDone)
        XCTAssertEqual(model.limitsProviders, [.codex])
        model.refreshProviderLimits(automatic: false)
        XCTAssertEqual(fixture.started.count, 3)
        _ = model.terminate()
    }

    func testARateLimitedAccountWaitsWithoutStartingItsCLIForAStatusCheck() async throws {
        let fixture = try AgentFixture(model: #"{"provider":"codex","model":"gpt-6.2-sol"}"#, providers: #"""
        {"pi:openai-codex":{"enabled":false},"pi:anthropic":{"enabled":false},"pi:github-copilot":{"enabled":false},
         "claude":{"enabled":false},"copilot":{"enabled":false},"opencode":{"enabled":false}}
        """#)
        defer { fixture.cleanUp() }
        var clock = Date()
        var reply = #"{"type":"limits","provider":"codex","error":"rate_limited","retryAfter":3479}"#
        let limits = ProviderLimitsStore(loginDirectory: fixture.root.appending(path: "pi"), now: { clock }, makeAgentHelper: {
            try ProviderLimitsTests.helper(replying: reply + "\n" + #"{"type":"done"}"#, in: fixture.root)
        })
        let model = fixture.open(now: { clock }, providerLimits: limits)
        defer { _ = model.terminate() }
        func read() async throws {
            model.refreshProviderLimits(automatic: true)
            let deadline = Date.now.addingTimeInterval(10)
            while limits.refreshing, Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(limits.refreshing)
        }
        model.checkAgents()
        let status = #"{"type":"agentStatus","provider":"codex","installed":true,"auth":"authenticated","supportsLimits":true,"models":[]}"#
        fixture.worker.emit(try JSONDecoder().decode(PiEvent.self, from: Data(status.utf8)))
        fixture.worker.emit(.statusDone)
        try await read()
        XCTAssertEqual(limits.limits[.codex]?.failure, .rateLimited)
        XCTAssertEqual(fixture.started.count, 1)

        // Starting the CLI would ask the limits endpoint again, and the account is signed in.
        clock = clock.addingTimeInterval(ProviderLimitsStore.agentRecheckInterval)
        reply = #"{"type":"limits","provider":"codex","error":"unavailable"}"#
        try await read()
        XCTAssertEqual(fixture.started.count, 1)
        XCTAssertEqual(limits.limits[.codex]?.failure, .unavailable)

        clock = clock.addingTimeInterval(ProviderLimitsStore.agentRecheckInterval)
        try await read()
        XCTAssertEqual(fixture.started.count, 2, "An unreadable account's CLI is checked again")
    }

    func testAgentModelOptionsComeFromTheStatusCheckAndAChosenOneReopensTheThread() throws {
        let fixture = try AgentFixture(model: #"{"provider": "codex", "model": "gpt-6.2-sol"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        let sol = ModelSettings(provider: .codex, model: "gpt-6.2-sol")
        // Until the agent's status check lists the model's options, it offers none.
        XCTAssertEqual(model.modelOptions(for: sol), .none)

        model.checkAgents()
        for json in [#"""
        {"provider": "codex", "installed": true, "auth": "authenticated", "models": [
          {"id": "gpt-6.2-sol", "name": "GPT-6.2 Sol", "efforts": ["low", "high", "ultra"], "defaultEffort": "high", "options": [
            {"id": "serviceTier", "label": "Service Tier", "type": "select", "currentValue": "default", "options": [
              {"id": "default", "label": "Standard"},
              {"id": "priority", "label": "Fast", "description": "2x speed, increased usage"},
              {"id": "ultrafast", "label": "Ultrafast"}]},
            {"id": "cyberAccessProgram", "label": "Cyber Access", "type": "select", "currentValue": "standard",
             "options": [{"id": "standard", "label": "Standard"}, {"id": "daybreakBlue", "label": "Daybreak Blue"}]}]},
          {"id": "gpt-6-luna", "name": "GPT-6 Luna"}]}
        """#, #"""
        {"provider": "claude", "installed": true, "auth": "authenticated", "models": [
          {"id": "claude-opus-4-6", "name": "Claude Opus 4.6", "efforts": ["low", "high"], "options": [
            {"id": "fastMode", "label": "Fast Mode", "type": "boolean"},
            {"id": "contextWindow", "label": "Context Window", "type": "select", "currentValue": "1m",
             "options": [{"id": "200k", "label": "200k"}, {"id": "1m", "label": "1M"}]}]},
          {"id": "claude-opus-5-5", "name": "Claude Opus 5.5", "efforts": ["low", "high"], "options": [
            {"id": "ultracode", "label": "Ultracode", "type": "boolean"}]},
          {"id": "claude-haiku-4-5", "name": "Claude Haiku 4.5", "options": [
            {"id": "thinking", "label": "Thinking", "type": "boolean", "currentValue": true}]}]}
        """#] {
            fixture.worker.emit(.agentStatus(try JSONDecoder().decode(AgentStatus.self, from: Data(json.utf8))))
        }
        fixture.worker.emit(.statusDone)

        // Codex: its speeds go to the footer and its cyber access programs under the effort levels.
        XCTAssertEqual(model.effort(for: sol).levels, [.low, .high, .ultra])
        // Without a choice it runs at Codex's own default for the model.
        XCTAssertEqual(model.effort(for: sol).selected, .high)
        XCTAssertEqual(model.effort(for: sol).defaultLevel, .high)
        // Commit messages keep their own default.
        XCTAssertEqual(model.effort(for: sol, defaultLevel: .commitMessageDefault).selected, .low)
        let codex = model.modelOptions(for: sol)
        let speed = try XCTUnwrap(codex.speed)
        XCTAssertEqual(speed.optionID, "serviceTier")
        XCTAssertEqual(speed.tiers.map(\.id), ["default", "priority", "ultrafast"])
        XCTAssertEqual(speed.tiers.map(\.label), ["Standard", "Fast", "Ultrafast"])
        XCTAssertEqual(speed.tiers.map(\.mark), [nil, .fast, .ultrafast])
        XCTAssertEqual(speed.tiers.map(\.detail), [nil, "2x speed, increased usage", nil])
        XCTAssertEqual(speed.selected.id, "default")
        XCTAssertEqual(codex.others.map(\.id), ["cyberAccessProgram"])
        XCTAssertEqual(codex.others.first?.valueLabel, String(localized: "Standard"))
        XCTAssertNil(model.modelOptions(for: ModelSettings(provider: .codex, model: "gpt-6-luna")).speed)
        // A value the model does not list runs at its default.
        var chosen = sol
        chosen.options = ["serviceTier": .choice("flex"), "cyberAccessProgram": .flag(true)]
        XCTAssertEqual(model.modelOptions(for: chosen).speed?.selected.id, "default")
        XCTAssertEqual(model.modelOptions(for: chosen).others.first?.value, .choice("standard"))

        // Claude: Fast Mode is Standard or Fast, Ultracode a switch beside it, the context window under the effort
        // levels, and Thinking takes the effort's place on a model with no effort levels.
        let opus46 = model.modelOptions(for: ModelSettings(provider: .claude, model: "claude-opus-4-6"))
        XCTAssertEqual(opus46.speed?.optionID, "fastMode")
        XCTAssertEqual(opus46.speed?.tiers.map(\.label), ["Standard", "Fast"])
        XCTAssertEqual(opus46.speed?.tiers.map(\.value), [.flag(false), .flag(true)])
        XCTAssertEqual(opus46.speed?.selected.value, .flag(false))
        XCTAssertEqual(opus46.others.map(\.valueLabel), ["1M"])
        XCTAssertEqual(opus46.others.first?.choices.map(\.isDefault), [false, true])
        let opus55 = model.modelOptions(for: ModelSettings(provider: .claude, model: "claude-opus-5-5"))
        XCTAssertEqual(opus55.ultracode?.isOn, false)
        XCTAssertNil(opus55.speed)
        let haiku = model.modelOptions(for: ModelSettings(provider: .claude, model: "claude-haiku-4-5"))
        XCTAssertEqual(haiku.thinking?.isOn, true)
        XCTAssertTrue(haiku.others.isEmpty)
        // Only agents keep options.
        var pi = ModelSettings(provider: .piCodex, model: "gpt-6.2-sol")
        pi.options = ["serviceTier": .choice("priority")]
        XCTAssertNil(try pi.validated().options)

        model.connect()
        fixture.worker.emit(.ready([]))
        let scope = try XCTUnwrap(model.draftProjectScope)
        // Choosing the value it already runs at saves nothing; one the model lacks is refused.
        XCTAssertTrue(model.chooseComposerModelOption("serviceTier", .choice("default"), in: scope))
        XCTAssertNil(model.conversation?.modelSelection)
        XCTAssertFalse(model.chooseComposerModelOption("serviceTier", .choice("flex"), in: scope))
        XCTAssertFalse(model.chooseComposerModelOption("fastMode", .flag(true), in: scope))
        XCTAssertTrue(model.chooseComposerModelOption("serviceTier", .choice("priority"), in: scope))
        XCTAssertTrue(model.chooseComposerModelOption("cyberAccessProgram", .choice("daybreakBlue"), in: scope))
        XCTAssertEqual(model.conversation?.modelSelection?.options,
                       ["serviceTier": .choice("priority"), "cyberAccessProgram": .choice("daybreakBlue")])
        XCTAssertEqual(model.modelOptions(for: model.effectiveModel).speed?.selected.mark, .fast)
        let reopened = try XCTUnwrap(fixture.worker.commands.compactMap { $0 as? OpenConversation }.last)
        XCTAssertEqual(reopened.config?.options?["serviceTier"], .choice("priority"))
        // The worker gets the options as plain JSON values.
        let sent = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reopened.config)) as? [String: Any]
        XCTAssertEqual(sent?["options"] as? [String: String], ["serviceTier": "priority", "cyberAccessProgram": "daybreakBlue"])
    }

    func testDisconnectAgentSessionEndsTheProcessAndReopensTheThreadOnItsSession() throws {
        let fixture = try AgentFixture(model: #"{"provider": "codex", "model": "gpt-6.2-sol"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        XCTAssertFalse(model.hasLiveAgentSession)
        model.connect()
        let first = fixture.worker
        XCTAssertTrue(model.hasLiveAgentSession)
        XCTAssertFalse(model.canDisconnectAgentSession, "Not while the thread opens.")
        first.emit(.ready([]))
        XCTAssertTrue(model.canDisconnectAgentSession)
        let threadID = try XCTUnwrap(model.conversation?.id)
        let starts = fixture.started.count

        model.disconnectAgentSession()
        XCTAssertTrue(first.closed, "The agent's process ends.")
        XCTAssertEqual(fixture.started.count, starts + 1)
        let second = fixture.worker
        XCTAssertFalse(second === first)
        let reopened = try XCTUnwrap(second.commands.compactMap { $0 as? OpenConversation }.last)
        XCTAssertEqual(reopened.threadID, threadID.uuidString, "The same thread opens again on its saved session.")
        XCTAssertEqual(model.conversation?.id, threadID)
        XCTAssertTrue(model.isReopeningForSettings, "The thread keeps its controls while the new process starts.")
        XCTAssertTrue(model.hasLiveAgentSession)
        XCTAssertFalse(model.canDisconnectAgentSession, "Disabled while the disconnect is under way.")
        XCTAssertNil(model.error)
        second.emit(.ready([]))
        XCTAssertTrue(model.canDisconnectAgentSession)

        model.shutdown()
        XCTAssertFalse(model.hasLiveAgentSession)
        model.disconnectAgentSession()
        model.disconnectAgentSession()
        XCTAssertEqual(model.toasts.toasts.map(\.title), [String(localized: "Could not disconnect agent session")],
                       "A second try replaces the first failure's toast.")
        XCTAssertEqual(model.toasts.toasts.first?.kind, .error)
        XCTAssertNil(model.error)
        XCTAssertEqual(fixture.started.count, starts + 1, "Nothing to disconnect starts nothing.")
        _ = model.terminate()
    }

    /// T3 Code closes Claude's session under a running turn: the turn fails with the reply it had so far, the queue
    /// holds, and the thread opens again on its saved session in a new process.
    func testDisconnectDuringATurnFailsTheTurnKeepsItsReplyAndHoldsTheQueue() throws {
        let fixture = try AgentFixture(model: #"{"provider": "claude", "model": "claude-next-1"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        model.connect()
        let first = fixture.worker
        first.emit(.ready([]))
        let prompt = try startTurn("Explain the change", in: model, worker: first)
        first.emit(.partial("Half of the"))
        model.draft = "Then fix it"
        model.queueDraft()
        XCTAssertEqual(model.queuedMessages.map(\.text), ["Then fix it"])
        XCTAssertFalse(model.queuePaused)
        XCTAssertTrue(model.canDisconnectAgentSession, "T3 Code offers it while a turn runs.")
        let starts = fixture.started.count

        model.disconnectAgentSession()
        XCTAssertEqual(first.commands.compactMap { $0 as? CancelPrompt }.map(\.turnID), [prompt.turnID],
                       "The turn ends before the process does.")
        XCTAssertFalse(first.closed)
        XCTAssertTrue(model.isDisconnectingAgentSession)
        XCTAssertFalse(model.canDisconnectAgentSession, "Held while the disconnect is under way.")
        XCTAssertEqual(model.phase, .running)
        XCTAssertEqual(fixture.started.count, starts)

        let user = ChatMessage(id: prompt.turnID.uuidString, role: .user, text: "Explain the change")
        let reply = ChatMessage(id: "reply", role: .assistant, text: "Half of the", incompleteReply: .interrupted)
        first.emit(.finished(turnID: prompt.turnID, [user, reply], error: nil))
        XCTAssertTrue(first.closed, "The agent's process ends with the turn.")
        XCTAssertEqual(fixture.started.count, starts + 1)
        let second = fixture.worker
        XCTAssertFalse(second === first)
        let reopened = try XCTUnwrap(second.commands.compactMap { $0 as? OpenConversation }.last)
        XCTAssertEqual(reopened.threadID, model.conversation?.id.uuidString)
        XCTAssertEqual(model.messages.map(\.text), ["Explain the change", "Half of the"], "The reply so far stays.")
        XCTAssertEqual(model.error, String(localized: "The provider event stream closed unexpectedly. Retry the turn; if it keeps failing, check the provider and server logs."))
        XCTAssertTrue(model.queuePaused, "A failed turn holds the queue, as in T3 Code.")
        XCTAssertFalse(model.isDisconnectingAgentSession)

        second.emit(.ready([user, reply]))
        XCTAssertEqual(model.phase, .ready)
        XCTAssertTrue(second.commands.compactMap { $0 as? SendPrompt }.isEmpty, "The held queue waits.")
        XCTAssertEqual(model.queuedMessages.map(\.text), ["Then fix it"])
        XCTAssertTrue(model.canDisconnectAgentSession)
        XCTAssertTrue(model.toasts.toasts.isEmpty)
        // The next message resumes the conversation in the new process.
        model.resumeQueuedMessages()
        XCTAssertEqual(second.commands.compactMap { $0 as? SendPrompt }.map(\.text), ["Then fix it"])
        _ = model.terminate()
    }

    /// T3 Code's provider switch: a model of another agent, or of a Pi account, picked in a started thread opens the
    /// thread on it in the same history folder, and the next message makes it the history's owner. The helpers hand
    /// the history over (Sidecar/provider-switch.test.mjs).
    func testAStartedThreadMovesToPiAndToAnotherAgentPickedInIt() throws {
        let fixture = try AgentFixture(model: #"{"provider": "codex", "model": "gpt-6.2-sol"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        model.connect()
        let first = fixture.worker
        first.emit(.ready([]))
        let prompt = try startTurn("Explain the change", in: model, worker: first)
        let user = ChatMessage(id: prompt.turnID.uuidString, role: .user, text: "Explain the change")
        let reply = ChatMessage(id: "reply", role: .assistant, text: "Done")
        first.emit(.finished(turnID: prompt.turnID, [user, reply], error: nil))
        XCTAssertEqual(model.conversation?.historyModel?.provider, .codex)
        let scope = try XCTUnwrap(model.draftProjectScope)
        let starts = fixture.started.count

        let folder = try XCTUnwrap(first.commands.compactMap { $0 as? OpenConversation }.last?.sessionDir)

        fixture.secrets[Provider.openai.rawValue] = "fixture-key"
        fixture.allowsPi = true
        let pi = ModelSettings(provider: .openai, model: Provider.openai.defaultModel)
        XCTAssertTrue(model.chooseComposerModel(.init(settings: pi, name: "Pi", unavailableReason: nil), in: scope))
        XCTAssertTrue(first.closed)
        XCTAssertEqual(fixture.started.count, starts, "Pi's helper opens the thread")
        let onPi = fixture.worker
        XCTAssertFalse(onPi === first)
        let moved = try XCTUnwrap(onPi.commands.compactMap { $0 as? OpenConversation }.last)
        XCTAssertEqual(moved.threadID, model.conversation?.id.uuidString)
        XCTAssertEqual(moved.sessionDir, folder)
        XCTAssertEqual(moved.config?.provider, .openai)
        // Until a message goes out the history is still Codex's, and the thread can go back to it.
        XCTAssertEqual(model.conversation?.historyModel?.provider, .codex)
        XCTAssertEqual(model.effectiveModel.provider, .openai)
        onPi.emit(.ready([user, reply]))
        XCTAssertEqual(model.messages.map(\.text), ["Explain the change", "Done"])
        let onward = try startTurn("Carry on", in: model, worker: onPi)
        XCTAssertEqual(model.conversation?.historyModel?.provider, .openai)
        let carried = ChatMessage(id: onward.turnID.uuidString, role: .user, text: "Carry on")
        let answer = ChatMessage(id: "answer", role: .assistant, text: "Carried")
        onPi.emit(.finished(turnID: onward.turnID, [user, reply, carried, answer], error: nil))

        let claude = ModelSettings(provider: .claude, model: Provider.claude.defaultModel)
        XCTAssertTrue(model.chooseComposerModel(.init(settings: claude, name: "Claude", unavailableReason: nil), in: scope))
        XCTAssertTrue(onPi.closed)
        XCTAssertEqual(fixture.started.last?.script, "agent-worker.mjs")
        let second = fixture.worker
        XCTAssertFalse(second === onPi)
        let reopened = try XCTUnwrap(second.commands.compactMap { $0 as? OpenConversation }.last)
        XCTAssertEqual(reopened.threadID, model.conversation?.id.uuidString)
        XCTAssertEqual(reopened.sessionDir, folder)
        XCTAssertEqual(reopened.config?.provider, .claude)
        XCTAssertEqual(model.conversation?.historyModel?.provider, .openai)
        XCTAssertEqual(model.effectiveModel.provider, .claude)
        second.emit(.ready([user, reply, carried, answer]))
        XCTAssertEqual(model.messages.map(\.text), ["Explain the change", "Done", "Carry on", "Carried"])
        _ = try startTurn("And on", in: model, worker: second)
        XCTAssertEqual(model.conversation?.historyModel?.provider, .claude)
        _ = model.terminate()
    }

    /// A command run from a reply reports back on its own: the thread gets the report as its next message, at once
    /// when it is idle and after the turn when one runs.
    func testACommandsReportGoesToTheThreadAsItsNextMessage() throws {
        let fixture = try AgentFixture(model: #"{"provider": "codex", "model": "gpt-6.2-sol"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        model.connect()
        let worker = fixture.worker
        worker.emit(.ready([]))
        let thread = try XCTUnwrap(model.conversation?.id)

        model.sendTerminalReport("The build failed.", to: thread)
        let first = try XCTUnwrap(worker.commands.compactMap { $0 as? SendPrompt }.last)
        XCTAssertEqual(first.text, "The build failed.")
        XCTAssertEqual(model.phase, .running)

        model.sendTerminalReport("The tests passed.", to: thread)
        XCTAssertEqual(worker.commands.compactMap { $0 as? SendPrompt }.count, 1, "A running turn is not interrupted.")
        XCTAssertEqual(model.queuedMessages.map(\.text).last, "The tests passed.")
        let user = ChatMessage(id: "u1", role: .user, text: "The build failed.", queuedID: first.queuedID)
        worker.emit(.finished(turnID: first.turnID, [user, ChatMessage(id: "a1", role: .assistant, text: "Fixed.")], error: nil))
        XCTAssertEqual(worker.commands.compactMap { $0 as? SendPrompt }.map(\.text), ["The build failed.", "The tests passed."])

        // A thread that is gone takes nothing.
        model.sendTerminalReport("Nobody listens.", to: UUID())
        XCTAssertEqual(worker.commands.compactMap { $0 as? SendPrompt }.count, 2)
        _ = model.terminate()
    }

    /// Codex shares one app-server between threads in T3 Code, so the disconnect interrupts its turn, as Stop does,
    /// and the queue goes on in the new process.
    func testDisconnectDuringACodexTurnInterruptsItAndTheQueueGoesOn() throws {
        let fixture = try AgentFixture(model: #"{"provider": "codex", "model": "gpt-6.2-sol"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        model.connect()
        let first = fixture.worker
        first.emit(.ready([]))
        let prompt = try startTurn("Explain the change", in: model, worker: first)
        model.draft = "Then fix it"
        model.queueDraft()

        model.disconnectAgentSession()
        let user = ChatMessage(id: prompt.turnID.uuidString, role: .user, text: "Explain the change")
        let reply = ChatMessage(id: "reply", role: .assistant, text: "Half of the", incompleteReply: .interrupted)
        first.emit(.finished(turnID: prompt.turnID, [user, reply], error: nil))
        XCTAssertTrue(first.closed)
        XCTAssertNil(model.error)
        XCTAssertFalse(model.queuePaused)
        let second = fixture.worker
        second.emit(.ready([user, reply]))
        XCTAssertEqual(second.commands.compactMap { $0 as? SendPrompt }.map(\.text), ["Then fix it"])
        _ = model.terminate()
    }

    /// After Stop timed out, the process that did not end its turn closes at once, and the turn keeps Stop's ending.
    func testDisconnectAfterAStopTimedOutClosesTheProcessAtOnce() throws {
        let fixture = try AgentFixture(model: #"{"provider": "claude", "model": "claude-next-1"}"#, providers: "{}")
        defer { fixture.cleanUp() }
        let model = fixture.open()
        model.connect()
        let first = fixture.worker
        first.emit(.ready([]))
        let prompt = try startTurn("Explain the change", in: model, worker: first)
        // Stop already timed out: the disconnect does not wait again.
        model.cancel()
        model.stopAcknowledgementExpired(turnID: prompt.turnID, threadID: model.conversation?.id, from: first)
        XCTAssertEqual(model.phase, .stopTimedOut)
        XCTAssertTrue(model.canDisconnectAgentSession)
        model.disconnectAgentSession()
        XCTAssertTrue(first.closed)
        XCTAssertFalse(fixture.worker === first)
        XCTAssertNil(model.error, "A stopped turn keeps Stop's ending.")
        XCTAssertTrue(model.isReopeningForSettings)
        _ = model.terminate()
    }

    private func startTurn(_ text: String, in model: WorkspaceModel, worker: AgentWorker) throws -> SendPrompt {
        model.draft = text
        model.send()
        let prompt = try XCTUnwrap(worker.commands.compactMap { $0 as? SendPrompt }.last)
        worker.emit(.history([ChatMessage(id: prompt.turnID.uuidString, role: .user, text: text)]))
        XCTAssertEqual(model.phase, .running)
        return prompt
    }

    /// T3 Code keeps a thread's token usage and compactions with the thread, so its context window reads the same
    /// after the thread or the app opens again; the windows Claude reports reach the threads opened after.
    func testContextWindowIsKeptPerThreadAndReadAgainAfterRelaunch() throws {
        let fixture = try AgentFixture(model: #"{"provider": "claude", "model": "claude-next-1"}"#,
                                       providers: #"{"claude": {"autoCompactWindow": "300000"}}"#)
        defer { fixture.cleanUp() }
        let reading = ThreadContextUsage(usedTokens: 180_000, maxTokens: 400_000, autoCompactThreshold: 267_000)
        let compacted = ThreadContextUsage(usedTokens: 30_000, maxTokens: 400_000)
        let threadID: UUID
        do {
            let model = fixture.open()
            model.connect()
            let opened = try XCTUnwrap(fixture.worker.commands.compactMap { $0 as? OpenConversation }.last)
            XCTAssertEqual(opened.runtime?.autoCompactWindow, "300000", "Claude's Auto-compact after goes to the worker.")
            XCTAssertNil(opened.contextWindows)
            fixture.worker.emit(.ready([]))
            let thread = try XCTUnwrap(model.conversation)
            threadID = thread.id
            XCTAssertNil(model.contextUsage(of: thread, provider: .claude))

            fixture.worker.emit(.contextUsage(reading))
            XCTAssertEqual(model.contextUsage(of: thread, provider: .claude), reading)
            XCTAssertNil(model.contextUsage(of: thread, provider: .codex), "A reading from another provider does not show.")
            fixture.worker.emit(.contextCompaction(afterTokens: 30_000))
            XCTAssertEqual(model.contextUsage(of: thread, provider: .claude), compacted,
                           "A newer compaction shows what it left, against the reading's window and without a threshold.")

            // A window Claude reported goes to the threads opened after it, for the rest of the app's run.
            fixture.worker.emit(.contextWindow(model: "claude-next-1", tokens: 400_000))
            model.shutdown()
            model.connect()
            let reopened = try XCTUnwrap(fixture.worker.commands.compactMap { $0 as? OpenConversation }.last)
            XCTAssertEqual(reopened.contextWindows, ["claude-next-1": 400_000])
            XCTAssertTrue(model.terminate())
        }

        do {
            let relaunched = fixture.open()
            let saved = try XCTUnwrap(relaunched.conversation)
            XCTAssertEqual(saved.id, threadID)
            XCTAssertEqual(relaunched.contextUsage(of: saved, provider: .claude), compacted)
            relaunched.connect()
            let opened = try XCTUnwrap(fixture.worker.commands.compactMap { $0 as? OpenConversation }.last)
            XCTAssertNil(opened.contextWindows, "Reported windows last as long as the app runs.")
            fixture.worker.emit(.ready([]))
            fixture.worker.emit(.contextUsage(reading))
            XCTAssertEqual(relaunched.contextUsage(of: saved, provider: .claude), reading, "A newer reading wins.")
            fixture.worker.emit(.contextCompaction(afterTokens: nil))
            XCTAssertNil(relaunched.contextUsage(of: saved, provider: .claude),
                         "A compaction that left no count leaves the context unknown.")
            fixture.worker.emit(.contextUsage(reading))
            fixture.worker.emit(.contextUsage(nil))
            XCTAssertNil(relaunched.contextUsage(of: saved, provider: .claude), "A fresh session starts with no reading.")
            XCTAssertNil(relaunched.threadContextRecords[saved.id])
            XCTAssertTrue(relaunched.terminate())
        }
        XCTAssertNil(fixture.open().threadContextRecords[threadID])
    }

    func testSidebarSearchFindsMessagesInAnAgentThreadsOwnHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let thread = SidebarMessageSearch.Thread(projectID: UUID(), threadID: UUID())
        var folder = root
        for component in WorkspaceStore.historyComponents(project: thread.projectID, conversation: thread.threadID) {
            folder.appendPathComponent(component, isDirectory: true)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("""
        {"id":"one","role":"user","text":"Rename the greeting"}
        {"id":"two","role":"assistant","text":"Renamed the greeting to hello"}
        {"truncated
        """.utf8).write(to: folder.appendingPathComponent(WorkspaceHistory.agentMessagesFile))

        let matches = try await SidebarMessageSearch(query: "greeting", threads: [thread]).matches(in: root)
        // The newest message that matches, as for Pi threads.
        XCTAssertEqual(matches[thread.threadID]?.messageID, "two")
        let occurrences = try await SidebarMessageSearch.occurrences(in: root, thread: thread, term: .literal("greeting"))
        XCTAssertEqual(occurrences.map(\.messageID), ["one", "two"])
    }

    /// A thread that ran on an agent and on Pi has a history of each, and the one it ran on last holds all of it
    /// (Sidecar/thread-history.mjs): Pi's session keeps the agent's records in an entry of its own.
    func testSidebarSearchReadsAThreadThatRanOnAnAgentAndOnPi() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let thread = SidebarMessageSearch.Thread(projectID: UUID(), threadID: UUID())
        var folder = root
        for component in WorkspaceStore.historyComponents(project: thread.projectID, conversation: thread.threadID) {
            folder.appendPathComponent(component, isDirectory: true)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let agentPart = """
        {"id":"one","role":"user","text":"Rename the greeting"}
        {"id":"two","role":"assistant","text":"Renamed the greeting to hello"}

        """
        let agentFile = folder.appendingPathComponent(WorkspaceHistory.agentMessagesFile)
        try Data(agentPart.utf8).write(to: agentFile)
        try Data("""
        {"type":"session","version":3,"id":"\(thread.threadID.uuidString)"}
        {"type":"custom","id":"held","parentId":null,"customType":"tncode.agentHistory","data":{"records":[\
        {"id":"one","role":"user","text":"Rename the greeting"},{"id":"note","kind":"handoff","turn":"one"},\
        {"id":"two","role":"assistant","text":"Renamed the greeting to hello"}]}}
        {"type":"message","id":"three","parentId":"held","message":{"role":"user","content":"Now shout the greeting"}}
        {"type":"message","id":"four","parentId":"three","message":{"role":"assistant","content":[{"type":"text","text":"The greeting shouts"}]}}

        """.utf8).write(to: folder.appendingPathComponent(thread.threadID.uuidString + ".jsonl"))

        // Last on Pi: its session has the agent's part and its own.
        var matches = try await SidebarMessageSearch(query: "greeting", threads: [thread]).matches(in: root)
        XCTAssertEqual(matches[thread.threadID]?.messageID, "four")
        var occurrences = try await SidebarMessageSearch.occurrences(in: root, thread: thread, term: .literal("greeting"))
        XCTAssertEqual(occurrences.map(\.messageID), ["one", "two", "three", "four"])

        // Back on the agent: its history took Pi's messages in and went on.
        try Data((agentPart + """
        {"id":"three","role":"user","text":"Now shout the greeting","source":"pi"}
        {"id":"four","role":"assistant","text":"The greeting shouts","source":"pi"}
        {"id":"five","role":"user","text":"Whisper the greeting"}

        """).utf8).write(to: agentFile)
        matches = try await SidebarMessageSearch(query: "greeting", threads: [thread]).matches(in: root)
        XCTAssertEqual(matches[thread.threadID]?.messageID, "five")
        occurrences = try await SidebarMessageSearch.occurrences(in: root, thread: thread, term: .literal("greeting"))
        XCTAssertEqual(occurrences.map(\.messageID), ["one", "two", "three", "four", "five"])
    }

    func testProvidersAreGroupedAsAgentsThenPiAndPiSignInsSayTheyRunOnPi() {
        XCTAssertEqual(Provider.agentInstances, [.codex, .claude, .copilot, .opencode])
        XCTAssertEqual(Provider.legacyPiInstances, [.piCodex, .piAnthropic, .piCopilot, .openai, .anthropic, .local])
        XCTAssertEqual(Provider.claude.instanceTitle(), "Claude")
        XCTAssertEqual(Provider.piAnthropic.instanceTitle(), String(localized: "Claude (Pi)"))
        XCTAssertEqual(Provider.piCopilot.instanceTitle(), String(localized: "GitHub Copilot (Pi)"))
        XCTAssertEqual(Provider.anthropic.instanceTitle(), Provider.anthropic.label)
        XCTAssertEqual(Provider.piCodex.instanceTitle(displayName: "Work"), "Work")
        let option = ComposerModelOption(settings: ModelSettings(provider: .piAnthropic, model: "claude-opus-5-5"),
                                         name: "Claude Opus 5.5", unavailableReason: nil)
        XCTAssertEqual(option.detail, String(localized: "Claude (Pi)"))
    }

    func testPiHasNoAutoModeAndRunsItAsSupervised() throws {
        XCTAssertEqual(ToolPermission.allCases, [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        XCTAssertEqual(ToolPermission.offered(by: .piCodex), [.supervised, .autoAcceptEdits, .fullAccess])
        XCTAssertEqual(ToolPermission.offered(by: .claude), ToolPermission.allCases)
        XCTAssertEqual(ToolPermission.auto.compatible(with: .piAnthropic), .supervised)
        XCTAssertEqual(ToolPermission.auto.compatible(with: .copilot), .auto)
        XCTAssertEqual(ToolPermission.fullAccess.compatible(with: .local), .fullAccess)
        XCTAssertEqual(try JSONDecoder().decode(ToolPermission.self, from: Data(#""auto""#.utf8)), .auto)
    }
}

@MainActor
private final class AgentFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private(set) var worker = AgentWorker()
    private(set) var started: [(script: String, cwd: String)] = []
    /// Every helper started, the latest last.
    private(set) var workers: [AgentWorker] = []
    /// The status checks sent, in order, with the helper each went to.
    var probes: [(request: AgentProbeRequest, worker: AgentWorker)] {
        workers.compactMap { worker in (worker.commands.first as? AgentProbeRequest).map { ($0, worker) } }
    }
    private(set) var keyReads = 0
    /// Keychain items the workspace can read, by account.
    var secrets: [String: String] = [:]
    /// A thread that moves to Pi starts Pi's helper.
    var allowsPi = false

    init(model: String, providers: String, legacyPermission: String? = "auto") throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let project = UUID(), thread = UUID()
        try Data("""
        {
          "projects": [{
            "id": "\(project)", "path": "\(root.path)", "title": "Fixture", "permission": \(legacyPermission.map { "\"\($0)\"" } ?? "null"),
            "selectedConversation": "\(thread)", "conversations": [{"id": "\(thread)", "title": "Agent", "archived": false}]
          }],
          "selectedProject": "\(project)",
          "model": \(model),
          "providers": \(providers)
        }
        """.utf8).write(to: root.appendingPathComponent("workspace.json"))
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    func open(now: @escaping () -> Date = Date.init, providerLimits: ProviderLimitsStore? = nil) -> WorkspaceModel {
        WorkspaceModel(root: root, keychainService: "dev.tncode.agent.fixture", now: now,
                       piAgentDirectory: root.appending(path: "pi"),
                       credentialExists: { self.secrets[$0] != nil },
                       readCredential: { account in
            self.keyReads += 1
            return self.secrets[account]
        }, makeProcess: { _, _ in
            if !self.allowsPi { XCTFail("Agent threads must not start Pi.") }
            self.worker = AgentWorker()
            self.workers.append(self.worker)
            return self.worker
        }, makeAgentProcess: { script, cwd in
            self.started.append((script, cwd))
            self.worker = AgentWorker()
            self.workers.append(self.worker)
            return self.worker
        }, providerLimits: providerLimits)
    }
}

private final class AgentWorker: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private(set) var commands: [any Encodable] = []
    private(set) var closed = false

    func send(_ command: any Encodable) throws { commands.append(command) }
    func close() {
        closed = true
        onEvent = nil
        onClose = nil
    }
    func emit(_ event: PiEvent) { onEvent?(event) }
}

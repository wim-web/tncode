import XCTest
@testable import tncode

/// Codex, Claude and GitHub Copilot run on their own program through agent-worker.mjs, as T3 Code runs them.
@MainActor
final class AgentProviderTests: XCTestCase {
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
        clock = clock.addingTimeInterval(ProviderLimitsStore.pollInterval)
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
        XCTAssertEqual(speed.tiers.map(\.label), [String(localized: "Standard"), String(localized: "Fast"),
                                                  String(localized: "Ultrafast")])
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

    func testProvidersAreGroupedAsAgentsThenPiAndPiSignInsSayTheyRunOnPi() {
        XCTAssertEqual(Provider.agentInstances, [.codex, .claude, .copilot])
        XCTAssertEqual(Provider.piInstances, [.piCodex, .piAnthropic, .piCopilot, .openai, .anthropic, .local])
        XCTAssertEqual(Provider.instanceOrder, Provider.agentInstances + Provider.piInstances)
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
    private(set) var keyReads = 0

    init(model: String, providers: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let project = UUID(), thread = UUID()
        try Data("""
        {
          "projects": [{
            "id": "\(project)", "path": "\(root.path)", "title": "Fixture", "permission": "auto", "allowEdits": false,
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

    func open(now: @escaping () -> Date = Date.init) -> WorkspaceModel {
        WorkspaceModel(root: root, keychainService: "dev.tncode.agent.fixture", now: now,
                       piAgentDirectory: root.appending(path: "pi"),
                       credentialExists: { _ in false },
                       readCredential: { _ in
            self.keyReads += 1
            return nil
        }, makeProcess: { _, _ in
            XCTFail("Agent threads must not start Pi.")
            return AgentWorker()
        }, makeAgentProcess: { script, cwd in
            self.started.append((script, cwd))
            self.worker = AgentWorker()
            return self.worker
        })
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

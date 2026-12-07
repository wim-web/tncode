import XCTest
@testable import tncode

@MainActor
final class PiCatalogTests: XCTestCase {
    private var previous = PiCatalog.current

    override func setUp() {
        super.setUp()
        previous = PiCatalog.current
    }

    override func tearDown() {
        PiCatalog.current = previous
        super.tearDown()
    }

    private static let zen = Provider.piAPIKey("opencode")!
    private static let bedrock = Provider.piAPIKey("amazon-bedrock")!
    private static let kimi = Provider.piSignIn("kimi-coding")!

    private static let catalog = PiCatalog(providers: [
        .init(id: "amazon-bedrock", name: "Amazon Bedrock", apiKey: .init(name: "AWS credentials or bearer token", keyOnly: false),
              defaultModel: "us.anthropic.claude-opus-5-5",
              models: [.init(id: "us.anthropic.claude-opus-5-5", name: "Claude Opus 5.5", levels: ["low", "high"])]),
        .init(id: "kimi-coding", name: "Kimi For Coding", oauth: .init(name: "Kimi Code (subscription)"),
              apiKey: .init(name: "Kimi API key", keyOnly: true), defaultModel: "kimi-for-coding",
              models: [.init(id: "kimi-for-coding", name: "Kimi For Coding")]),
        .init(id: "openai", name: "OpenAI", oauth: .init(name: "OpenAI (ChatGPT subscription)"),
              apiKey: .init(name: "OpenAI API key", keyOnly: true), defaultModel: "gpt-6.2-sol",
              models: [.init(id: "gpt-6.2-sol", name: "GPT-6.2 Sol")]),
        .init(id: "openai-codex", name: "OpenAI Codex", oauth: .init(name: "OpenAI (ChatGPT Plus/Pro)"),
              defaultModel: "gpt-6.2-sol", models: [.init(id: "gpt-6.2-sol", name: "GPT-6.2 Sol", levels: ["low", "medium", "high"])]),
        .init(id: "opencode", name: "OpenCode Zen", apiKey: .init(name: "OpenCode API key", keyOnly: true),
              defaultModel: "kimi-k2.7-code", models: [
                  .init(id: "kimi-k2.7-code", name: "Kimi K2.7 Code", levels: ["off", "low", "high"], images: true),
                  .init(id: "big-pickle", name: "Big Pickle"),
              ]),
        // An ID no provider instance can carry is left out.
        .init(id: "../escape", name: "Escape", apiKey: .init(name: "Key", keyOnly: true), models: []),
    ])

    func testEveryPiProviderHasASignInAndAnAPIKeyInstance() throws {
        XCTAssertEqual(Self.zen.rawValue, "pi-key:opencode")
        XCTAssertEqual(Provider.piAPIKey("openai"), .openai)
        XCTAssertEqual(Provider.piAPIKey("anthropic"), .anthropic)
        XCTAssertEqual(Self.kimi.rawValue, "pi:kimi-coding")
        XCTAssertEqual(Provider.piSignIn("openai-codex"), .piCodex)
        XCTAssertEqual(Self.zen.piAPIKeyProviderID, "opencode")
        XCTAssertNil(Self.zen.piProviderID)
        XCTAssertEqual(Self.zen.authKind, .apiKey)
        XCTAssertEqual(Self.kimi.authKind, .piSignIn)
        XCTAssertEqual(Self.kimi.piCatalogID, "kimi-coding")
        for invalid in ["", "pi:", "pi-key:", "pi:../x", "pi-key:Open", "pi:-x", "unknown", "pi:" + String(repeating: "a", count: 65)] {
            XCTAssertNil(Provider(rawValue: invalid), invalid)
        }

        let saved = try JSONEncoder().encode([Self.zen, .codex, .local])
        XCTAssertEqual(String(decoding: saved, as: UTF8.self), #"["pi-key:opencode","codex","local"]"#)
        XCTAssertEqual(try JSONDecoder().decode([Provider].self, from: saved), [Self.zen, .codex, .local])
        XCTAssertThrowsError(try JSONDecoder().decode(Provider.self, from: Data(#""pi-key:../x""#.utf8)))
    }

    func testCatalogNamesItsInstancesAndOffersEachSignInAndKey() throws {
        PiCatalog.current = Self.catalog
        XCTAssertNil(Self.catalog.provider("../escape"))
        XCTAssertEqual(Self.zen.label, String(localized: "\("OpenCode Zen") (API key)"))
        XCTAssertEqual(Self.zen.defaultModel, "kimi-k2.7-code")
        XCTAssertTrue(Self.zen.asksOnlyForKey)
        XCTAssertFalse(Self.bedrock.asksOnlyForKey)
        XCTAssertEqual(Self.kimi.label, "Kimi Code (subscription)")
        XCTAssertEqual(Self.kimi.logoInitial, "K")
        // tncode's own names stay.
        XCTAssertEqual(Provider.piCodex.label, "ChatGPT")
        XCTAssertEqual(Provider.openai.label, String(localized: "OpenAI (API key)"))
        // ChatGPT's second sign-in stays retired.
        XCTAssertEqual(Self.catalog.signIns, [Self.kimi, .piCodex])
        XCTAssertEqual(Self.catalog.apiKeys, [Self.bedrock, Provider.piAPIKey("kimi-coding")!, .openai, Self.zen])

        let decoded = try JSONDecoder().decode(PiCatalog.self, from: JSONEncoder().encode(Self.catalog))
        XCTAssertEqual(decoded, Self.catalog)
        // A provider this version cannot read is left out, not the whole catalog.
        let partial = try JSONDecoder().decode(PiCatalog.self, from: Data(
            #"{"providers":[{"id":"zai","name":"Z.AI","models":[]},{"id":"broken"}]}"#.utf8))
        XCTAssertEqual(partial.providers.map(\.id), ["zai"])
    }

    func testSavedCatalogGivesEveryRouteItsModelsAndEffortsAtLaunch() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "pi-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try WorkspaceStore(root: root).save(Workspace(model: .chatGPT, welcomeCompleted: true))
        try WorkspaceStore(root: root).savePiCatalog(Self.catalog)
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.pi-catalog-test",
                                   piAgentDirectory: root.appendingPathComponent("pi"),
                                   credentialExists: { _ in false }, readCredential: { _ in nil },
                                   makeCatalogHelper: { throw WorkspaceError("No sidecar in tests.") })
        XCTAssertNil(model.startupFailure)
        XCTAssertEqual(model.piCatalog, Self.catalog)
        XCTAssertEqual(model.reportedModels(for: Self.zen).map(\.id), ["big-pickle", "kimi-k2.7-code"])
        XCTAssertEqual(model.reportedModels(for: Self.kimi).map(\.id), ["kimi-for-coding"])
        XCTAssertEqual(model.effort(for: ModelSettings(provider: Self.zen, model: "kimi-k2.7-code")).levels, [.off, .low, .high])
        XCTAssertEqual(model.modelName(ModelSettings(provider: Self.zen, model: "big-pickle")), "Big Pickle")
    }

    func testFirstLaunchListsRowsSetUpOrInUseThenAddAndRemoveKeepTheList() throws {
        PiCatalog.current = Self.catalog
        let root = FileManager.default.temporaryDirectory.appending(path: "pi-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = root.appendingPathComponent("pi")
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        // Kimi Code was signed in with Pi itself.
        try Data(#"{"kimi-coding":{"type":"oauth","access":"a","refresh":"r","expires":1}}"#.utf8)
            .write(to: agent.appendingPathComponent("auth.json"))
        let thread = Conversation(id: UUID(), title: "Local", isDraft: false,
                                  historyModel: ModelSettings(provider: .local, model: "llama"))
        let project = Project(id: UUID(), path: "/tmp", title: "Project", conversations: [thread],
                              modelOverride: ModelSettings(provider: .anthropic, model: "claude-sonnet-4-6"))
        try WorkspaceStore(root: root).save(Workspace(projects: [project], model: .chatGPT, welcomeCompleted: true))
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.pi-catalog-test", piAgentDirectory: agent,
                                   credentialExists: { _ in XCTFail("Launch reads nothing from the Keychain"); return false },
                                   readCredential: { _ in nil },
                                   makeCatalogHelper: { throw WorkspaceError("No sidecar in tests.") })
        XCTAssertNil(model.startupFailure)
        XCTAssertEqual(model.piInstances, [.piCodex, .anthropic, .local, Self.kimi])
        // Listing them writes nothing until a row is added or removed.
        let index = root.appendingPathComponent(WorkspaceStore.indexName)
        XCTAssertNil(try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: index)).piProviders)
        XCTAssertEqual(model.instanceOrder, Provider.agentInstances + [.piCodex, .anthropic, .local, Self.kimi])
        XCTAssertEqual(model.addablePiInstances.signIns, [Self.kimi, .piCodex])

        try model.addPiProvider(Self.zen)
        try model.addPiProvider(Self.zen)
        try model.addPiProvider(.piOpenAI)
        XCTAssertEqual(model.piInstances, [.piCodex, .anthropic, .local, Self.kimi, Self.zen])
        let saved = try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: root.appendingPathComponent(WorkspaceStore.indexName)))
        XCTAssertEqual(saved.piProviders, ["pi:openai-codex", "anthropic", "local", "pi:kimi-coding", "pi-key:opencode"])

        // A default model's row stays; another one leaves with its settings.
        XCTAssertTrue(model.defaultModelUses(.piCodex))
        XCTAssertThrowsError(try model.removePiProvider(.piCodex))
        try model.updateProviderPreferences(Self.kimi) { $0.displayName = "Kimi" }
        try model.removePiProvider(Self.kimi)
        XCTAssertEqual(model.piInstances, [.piCodex, .anthropic, .local, Self.zen])
        XCTAssertNil(model.workspace.providers?[Self.kimi.rawValue])
    }

    func testAnAddedKeyProviderJoinsThePickersOnceItsKeyIsSaved() throws {
        PiCatalog.current = Self.catalog
        let root = FileManager.default.temporaryDirectory.appending(path: "pi-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try WorkspaceStore(root: root).save(Workspace(model: .chatGPT, welcomeCompleted: true))
        try WorkspaceStore(root: root).savePiCatalog(Self.catalog)
        var keys: Set<String> = []
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.pi-catalog-test",
                                   piAgentDirectory: root.appendingPathComponent("pi"),
                                   credentialExists: { keys.contains($0) }, readCredential: { _ in nil },
                                   makeCatalogHelper: { throw WorkspaceError("No sidecar in tests.") })
        func offered(_ options: [ComposerModelOption]) -> [ComposerModelOption] {
            options.filter { $0.settings.provider == Self.zen }
        }
        // A saved key alone does not list the provider; neither does a listed row without a key.
        keys.insert(Self.zen.rawValue)
        XCTAssertTrue(offered(model.composerModelOptions()).isEmpty)
        keys = []
        try model.addPiProvider(Self.zen)
        XCTAssertTrue(offered(model.composerModelOptions()).isEmpty)

        keys.insert(Self.zen.rawValue)
        let composer = offered(model.composerModelOptions())
        XCTAssertEqual(composer.first?.settings, ModelSettings(provider: Self.zen, model: "kimi-k2.7-code"))
        XCTAssertEqual(Set(composer.map(\.settings.model)), ["kimi-k2.7-code", "big-pickle"])
        let defaults = offered(model.defaultModelOptions(current: .chatGPT))
        XCTAssertEqual(Set(defaults.map(\.settings.model)), ["kimi-k2.7-code", "big-pickle"])
        XCTAssertEqual(defaults.compactMap(\.unavailableReason), [])
    }

    func testOnlyTheKeyInsideAGuidedCredentialIsSecret() throws {
        let credential = PiAPIKeyCredential(key: "bearer-token-1", env: ["AWS_PROFILE": "work"])
        XCTAssertEqual(credential.stored, #"{"env":{"AWS_PROFILE":"work"},"key":"bearer-token-1"}"#)
        XCTAssertEqual(PiAPIKeyCredential(stored: credential.stored), credential)
        XCTAssertEqual(PiAPIKeyCredential.secret(in: credential.stored), "bearer-token-1")
        XCTAssertEqual(PiAPIKeyCredential.secret(in: PiAPIKeyCredential(env: ["AWS_PROFILE": "work"]).stored), "")
        XCTAssertEqual(PiAPIKeyCredential.secret(in: PiAPIKeyCredential().stored), "")
        XCTAssertEqual(PiAPIKeyCredential.secret(in: "sk-plain-key"), "sk-plain-key")
        XCTAssertNil(PiAPIKeyCredential(stored: "sk-plain-key"))
    }

    func testLoginNotesKeepOnlyWebLinksAndCredentialsDecode() throws {
        let note = try JSONDecoder().decode(ProviderLoginEvent.self, from: Data(#"""
            {"type":"login","step":"info","message":"Bedrock reads AWS profiles.",
             "links":[{"url":"https://docs.aws.amazon.com/x","label":"AWS"},{"url":"file:///etc/passwd"}]}
            """#.utf8))
        guard case let .info(info) = note else { return XCTFail("Expected a note") }
        XCTAssertEqual(info.message, "Bedrock reads AWS profiles.")
        XCTAssertEqual(info.links?.map(\.url.absoluteString), ["https://docs.aws.amazon.com/x"])

        let credential = try JSONDecoder().decode(ProviderLoginEvent.self, from: Data(
            #"{"type":"login","step":"credential","env":{"AWS_PROFILE":"work"}}"#.utf8))
        guard case let .credential(saved) = credential else { return XCTFail("Expected a credential") }
        XCTAssertEqual(saved, PiAPIKeyCredential(env: ["AWS_PROFILE": "work"]))
    }
}

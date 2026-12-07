import XCTest
@testable import tncode

final class ModelSettingsTests: XCTestCase {
    @MainActor
    func testChangingDefaultsPreservesLegacyHistoriesAtomically() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = ModelSettings(provider: .local, model: "previous", endpoint: "http://localhost:43210/v1")
        let next = ModelSettings(provider: .local, model: "next", endpoint: "http://localhost:43211/v1")
        let sent = Conversation(id: UUID(), title: "Submitted", archived: true, isDraft: false)
        let legacy = Conversation(id: UUID(), title: "Legacy")
        let pending = Conversation(id: UUID(), title: "Waiting for receipt", isDraft: true,
                                   composerText: "Possibly sent", composerSubmission: .init(previousUserMessageID: nil))
        let draft = Conversation(id: UUID(), title: "Draft", isDraft: true, composerText: "Unsent")
        let project = Project(id: UUID(), path: root.path, title: "Project", conversations: [sent, legacy, pending, draft],
                              selectedConversation: draft.id)
        let index = root.appendingPathComponent("workspace.json")
        do {
            let store = try WorkspaceStore(root: root)
            try store.save(.init(projects: [project], selectedProject: project.id, model: old))
            let directory = store.history(project: project.id, conversation: legacy.id)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(#"{"type":"session","version":3}"#.utf8).write(to: directory.appendingPathComponent("legacy.jsonl"))
        }
        let model = WorkspaceModel(root: root, keychainService: UUID().uuidString, makeProcess: { _, _ in
            throw WorkspaceError("This test inspects routing before a helper starts.")
        })
        let original = try Data(contentsOf: index)
        let blocked = root.appendingPathComponent("workspace.previous.json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        XCTAssertThrowsError(try model.applySettings(next, in: .workspace, newKey: "", removeKey: false))
        XCTAssertEqual(try Data(contentsOf: index), original)
        XCTAssertEqual(model.workspace.model, old)
        try FileManager.default.removeItem(at: blocked)
        try model.applySettings(next, in: .workspace, newKey: "", removeKey: false)

        let saved = try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: index))
        let restored = try XCTUnwrap(saved.activeProject)
        for id in [sent.id, legacy.id, pending.id] {
            let thread = try XCTUnwrap(restored.conversations.first { $0.id == id })
            XCTAssertEqual(thread.historyModel, old)
            XCTAssertEqual(saved.modelSettings(for: thread, in: restored), old)
        }
        let unsent = try XCTUnwrap(restored.conversations.first { $0.id == draft.id })
        XCTAssertNil(unsent.historyModel)
        XCTAssertEqual(saved.modelSettings(for: unsent, in: restored), next)
        XCTAssertEqual(unsent.composerText, draft.composerText)
        XCTAssertEqual(restored.selectedConversation, draft.id)
    }

    @MainActor
    func testLegacySettingsProjectOverrideAndReset() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let a = UUID()
        let b = UUID()
        for name in ["A", "B"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        let index = root.appendingPathComponent("workspace.json")
        let keychainService = "dev.tncode.model-key.fixture.\(root.lastPathComponent)"
        try Data("""
        {
          "projects": [
            {"id":"\(a)","title":"A","path":"\(root.path)/A","allowEdits":false,"conversations":[]},
            {"id":"\(b)","title":"B","path":"\(root.path)/B","allowEdits":false,"conversations":[]}
          ],
          "selectedProject":"\(a)",
          "model":{"provider":"openai","model":"gpt-5-mini","endpoint":"http://127.0.0.1:11434/v1","contextWindow":8192}
        }
        """.utf8).write(to: index)

        do {
            let model = WorkspaceModel(root: root, keychainService: keychainService)
            try expect(model.error == nil && model.project?.modelOverride == nil, "Legacy project inherits on load")
            try expect(model.effectiveModel.model == "gpt-5-mini", "A shows the legacy model")
            try expect(model.effectiveModel.validated().account == "openai", "A inherits the provider account")
            try model.applySettings(model.effectiveModel, in: .project(a), newKey: "", removeKey: false)
            try expect(model.project?.modelOverride == nil, "Saving unchanged inherited values leaves A inheriting")

            let override = ModelSettings(provider: .local, model: " fixture-a ",
                                         endpoint: " http://LOCALHOST:11435/v1// ", contextWindow: 16384,
                                         localTools: true)
            try model.applySettings(override, in: .project(a), newKey: "", removeKey: false)
            try expect(model.effectiveModel.model == "fixture-a" && model.effectiveModel.supportsTools,
                       "A uses its own model and tool capability")
            try expect(model.effectiveModel.contextWindow == 16384, "A uses its own context window")
            try expect(model.effectiveModel.validated().account == "local:http://localhost:11435/v1",
                       "Repeated validation binds A to the same loopback account")

            model.selectProject(b)
            try expect(model.project?.modelOverride == nil && model.effectiveModel.model == "gpt-5-mini",
                       "B still inherits the workspace model")
            try expect(model.effectiveModel.validated().account == "openai", "B still uses the inherited account")
            let newDefault = ModelSettings(provider: .anthropic, model: "claude-sonnet-4-6", thinkingLevel: .high)
            try model.applySettings(newDefault, in: .workspace, newKey: "", removeKey: false)
            try expect(model.effectiveModel == newDefault && model.project?.modelOverride == nil,
                       "Workspace changes reach B through inheritance")
            model.selectProject(a)
            try expect(model.effectiveModel.model == "fixture-a", "Workspace changes leave A’s override intact")
        }

        do {
            let reopened = WorkspaceModel(root: root, keychainService: keychainService)
            try expect(reopened.project?.id == a && reopened.project?.modelOverride != nil, "A’s override survives reloading")
            try expect(reopened.effectiveModel.validated().account == "local:http://localhost:11435/v1",
                       "Reopened A resolves the override’s account")
            reopened.selectProject(b)
            try expect(reopened.project?.modelOverride == nil && reopened.effectiveModel.thinkingLevel == .high,
                       "B inherits the saved thinking level after reloading")
            reopened.selectProject(a)
            try reopened.resetProjectModel(a)
            try reopened.resetProjectModel(a)
            try expect(reopened.project?.modelOverride == nil && reopened.effectiveModel == reopened.workspace.model,
                       "Reset returns A to inheritance and can be repeated")
            try expect(reopened.effectiveModel.validated().account == "anthropic",
                       "Reset rebinds A to the current default provider account")
        }

        let reopened = WorkspaceModel(root: root, keychainService: keychainService)
        try expect(reopened.project?.id == a && reopened.project?.modelOverride == nil &&
                   reopened.effectiveModel.thinkingLevel == .high, "Reset survives reloading")
    }

    /// T3 Code's sticky model selection: drafts not sent yet start with the last composer pick, ahead of a project's
    /// own model unless Start new threads with puts projects first. Sent threads keep following their project.
    func testDraftsStartWithTheLastPickInTheOrderSettingsChooses() {
        let base = ModelSettings(provider: .local, model: "default", endpoint: "http://localhost:43210/v1")
        var own = base
        own.model = "project"
        var picked = base
        picked.model = "picked"
        picked.thinkingLevel = .high
        let draft = Conversation(id: UUID(), title: "Draft", isDraft: true)
        let sent = Conversation(id: UUID(), title: "Sent", isDraft: false)
        let launching = Conversation(id: UUID(), title: "Launching", isDraft: true,
                                     composerSubmission: .init(previousUserMessageID: nil))
        var chosen = draft
        chosen.modelSelection = base
        let withOwn = Project(id: UUID(), path: "/fixture/a", title: "A", conversations: [draft, sent], modelOverride: own)
        let inheriting = Project(id: UUID(), path: "/fixture/b", title: "B", conversations: [draft])
        var workspace = Workspace(projects: [withOwn, inheriting], model: base)

        XCTAssertEqual(workspace.modelSettings(for: draft, in: withOwn), own, "Without a pick nothing changes.")
        XCTAssertEqual(workspace.modelSettings(for: draft, in: inheriting), base)

        workspace.lastPickedModel = picked
        XCTAssertEqual(workspace.modelSettings(for: draft, in: withOwn), picked)
        XCTAssertEqual(workspace.modelSettings(for: draft, in: inheriting), picked)
        XCTAssertEqual(workspace.modelSettings(for: nil, in: withOwn), picked, "A project with no thread open starts new.")
        XCTAssertEqual(workspace.modelSettings(for: sent, in: withOwn), own)
        XCTAssertEqual(workspace.modelSettings(for: launching, in: withOwn), own, "A first send in progress has left the draft state.")
        XCTAssertEqual(workspace.modelSettings(for: chosen, in: withOwn), base, "A draft's own pick comes first.")

        workspace.newThreadModelPriority = .project
        XCTAssertEqual(workspace.modelSettings(for: draft, in: withOwn), own)
        XCTAssertEqual(workspace.modelSettings(for: draft, in: inheriting), picked)
        XCTAssertEqual(workspace.newThreadModel(in: nil), picked)
    }

    /// The first send fixes the model a draft started on, so the next pick elsewhere can't move the thread. A draft
    /// that started on its project's model is left to follow it, as before.
    func testFirstSendFixesALastPickThatDiffersFromTheProjectModel() throws {
        let base = ModelSettings(provider: .local, model: "default", endpoint: "http://localhost:43210/v1")
        var own = base
        own.model = "project"
        var picked = base
        picked.model = "picked"
        let ownDraft = Conversation(id: UUID(), title: "Own", isDraft: true)
        let inheritedDraft = Conversation(id: UUID(), title: "Inherited", isDraft: true)
        let idleDraft = Conversation(id: UUID(), title: "Not sent", isDraft: true)
        let withOwn = Project(id: UUID(), path: "/fixture/a", title: "A", conversations: [ownDraft, idleDraft],
                              modelOverride: own)
        let inheriting = Project(id: UUID(), path: "/fixture/b", title: "B", conversations: [inheritedDraft])

        func sendFirstMessages(priority: NewThreadModelPriority?) -> Workspace {
            var previous = Workspace(projects: [withOwn, inheriting], model: base, lastPickedModel: picked)
            previous.newThreadModelPriority = priority
            var next = previous
            next.projects[0].conversations[0].historyModel = picked
            next.projects[0].conversations[0].composerSubmission = .init(previousUserMessageID: nil)
            next.projects[1].conversations[0].recordPrompt("Sent")
            next.projects[1].conversations[0].historyModel = picked
            next.pinNewThreadModels(leaving: previous)
            next.lastPickedModel = base
            return next
        }

        let lastPickFirst = sendFirstMessages(priority: nil)
        XCTAssertEqual(lastPickFirst.projects[0].conversations[0].modelSelection, picked)
        XCTAssertEqual(lastPickFirst.projects[1].conversations[0].modelSelection, picked)
        XCTAssertNil(lastPickFirst.projects[0].conversations[1].modelSelection, "An unsent draft keeps following the last pick.")
        XCTAssertEqual(lastPickFirst.modelSettings(for: lastPickFirst.projects[0].conversations[0],
                                                   in: lastPickFirst.projects[0]), picked)
        XCTAssertEqual(lastPickFirst.modelSettings(for: lastPickFirst.projects[0].conversations[1],
                                                   in: lastPickFirst.projects[0]), base)

        let projectFirst = sendFirstMessages(priority: .project)
        XCTAssertNil(projectFirst.projects[0].conversations[0].modelSelection)
        XCTAssertEqual(projectFirst.modelSettings(for: projectFirst.projects[0].conversations[0],
                                                  in: projectFirst.projects[0]), own)
        XCTAssertEqual(projectFirst.projects[1].conversations[0].modelSelection, picked)

        var unpicked = Workspace(projects: [withOwn, inheriting], model: base)
        let before = unpicked
        unpicked.projects[1].conversations[0].recordPrompt("Sent")
        unpicked.projects[1].conversations[0].historyModel = base
        unpicked.pinNewThreadModels(leaving: before)
        XCTAssertNil(unpicked.projects[1].conversations[0].modelSelection, "Without a pick threads follow Settings as before.")
    }

    private func expect(_ pass: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try pass() else { throw WorkspaceError(message) }
    }
}

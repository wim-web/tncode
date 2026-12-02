import XCTest
@testable import tncode

@MainActor
final class AgentPullRequestTests: XCTestCase {
    func testRepositoryGuardApprovalAndCancelledMergeUseMockCLI() async throws {
        let fixture = try PullRequestAgentFixture()
        defer { fixture.close() }
        let model = fixture.open()
        defer { model.terminate() }
        let worker = try XCTUnwrap(fixture.workers.last, model.error ?? "Missing worker")
        let prompt = try worker.start(in: model)
        let wrong = try worker.invoke(.read, arguments: ["url": "https://github.com/fixture/other/pull/42"],
                                      thread: fixture.owner, prompt: prompt)
        try await until { worker.result(wrong) != nil }
        XCTAssertTrue(try XCTUnwrap(worker.result(wrong)?.error).contains("fixture/workspace"))

        let merge = ["number": 42, "expectedHeadSha": String(repeating: "a", count: 40)] as [String: Any]
        let cancelled = try worker.invoke(.merge, arguments: merge, thread: fixture.owner, prompt: prompt)
        try await until { model.pendingToolApproval?.requestID == cancelled.uuidString }
        XCTAssertNil(fixture.writes)
        try worker.emitJSON(["type": "pullRequestToolCancelled", "requestID": cancelled.uuidString,
                             "threadID": fixture.owner.uuidString, "turnID": prompt.turnID.uuidString])
        XCTAssertNil(model.pendingToolApproval)
        model.respond(to: cancelled.uuidString, with: .approve)
        XCTAssertNil(fixture.writes)

        let approved = try worker.invoke(.merge, arguments: merge, thread: fixture.owner, prompt: prompt)
        try await until { model.pendingToolApproval?.requestID == approved.uuidString }
        XCTAssertTrue(try XCTUnwrap(model.pendingToolApproval?.details).contains("https://github.com/fixture/workspace/pull/42"))
        model.respond(to: approved.uuidString, with: .approve)
        try await until { worker.result(approved) != nil }
        XCTAssertNil(worker.result(approved)?.error)
        XCTAssertEqual(fixture.writes, "merge\n")
    }

    func testWatchQueuesForItsOwnerAcrossSelectionAndRestart() async throws {
        let fixture = try PullRequestAgentFixture(permission: .fullAccess)
        defer { fixture.close() }
        let scope: ThreadGitHubScope
        let reference: GitHubPullRequestReference
        let pending: PullRequestWatchWake
        do {
            let model = fixture.open()
            let originalWorker = try XCTUnwrap(fixture.workers.last, model.error ?? "Missing worker")
            let active = try originalWorker.start(in: model)
            let watch = try originalWorker.invoke(.watch, arguments: ["number": 42, "until": "merged"],
                                                  thread: fixture.owner, prompt: active)
            try await until { originalWorker.result(watch) != nil }
            XCTAssertNil(originalWorker.result(watch)?.error)
            scope = try XCTUnwrap(model.gitHubScope)
            reference = try XCTUnwrap(model.conversation?.pullRequestLinks.first?.reference)
            XCTAssertTrue(model.isWatchingPullRequest(reference, in: scope))
            await model.pollPullRequestWatches()
            XCTAssertNil(model.conversation?.pullRequestWakes)
            try fixture.phase("changed")
            await model.pollPullRequestWatches()
            pending = try XCTUnwrap(model.conversation?.pullRequestWakes?.first)
            XCTAssertEqual(pending.changes.count, 3)
            XCTAssertEqual(originalWorker.prompts.count, 1)

            XCTAssertTrue(model.terminate())
        }
        let model = fixture.open(connect: false)
        defer { model.terminate() }
        model.selectConversation(fixture.other, in: scope.projectID)
        let visible = try XCTUnwrap(fixture.workers.last)
        visible.emit(.ready([]))
        await model.pollPullRequestWatches()
        let background = try XCTUnwrap(fixture.workers.last)
        XCTAssertFalse(visible === background)
        XCTAssertEqual(background.open?.threadID, fixture.owner.uuidString)
        XCTAssertEqual(model.conversation?.id, fixture.other)
        background.emit(.ready([]))
        let wake = try XCTUnwrap(background.prompts.first)
        XCTAssertEqual(wake.queuedID, pending.id)
        XCTAssertTrue(wake.text.contains("New pull request comments or reviews"))
        let receipt = ChatMessage(id: wake.turnID.uuidString, role: .user, text: wake.text, queuedID: pending.id)
        background.emit(.finished(turnID: wake.turnID, [receipt], error: nil))
        await model.pollPullRequestWatches()
        XCTAssertTrue(fixture.workers.last === background)
        XCTAssertNil(fixture.savedOwner(model)?.pullRequestWakes)

        try fixture.phase("merged")
        await model.pollPullRequestWatches()
        let terminal = try XCTUnwrap(fixture.workers.last)
        terminal.emit(.ready([receipt]))
        let merged = try XCTUnwrap(terminal.prompts.first)
        XCTAssertTrue(merged.text.contains("was merged"))
        XCTAssertFalse(model.isWatchingPullRequest(reference, in: scope))
        XCTAssertEqual(fixture.savedOwner(model)?.pullRequestLinks.first?.reference, reference)
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The PR tool did not respond.")
    }
}

@MainActor
private final class PullRequestAgentFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let owner = UUID()
    let other = UUID()
    private let project = UUID()
    private let key = UUID().uuidString
    var workers: [PullRequestAgentWorker] = []
    private weak var model: WorkspaceModel?
    private var checkout: URL { root.appendingPathComponent("checkout", isDirectory: true) }

    init(permission: ToolPermission = .supervised) throws {
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.currentDirectoryURL = checkout
        process.arguments = ["init", "--quiet"]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw WorkspaceError("Fixture init failed.") }
        let config = checkout.appendingPathComponent(".git/config")
        let text = try String(contentsOf: config, encoding: .utf8)
        try (text + "\n[remote \"origin\"]\n\turl = https://github.com/fixture/workspace.git\n")
            .write(to: config, atomically: true, encoding: .utf8)
        try phase("initial")
        try Data("""
        {
          "projects": [{
            "id": "\(project)", "path": "\(checkout.path)", "title": "Fixture",
            "permission": "\(permission.rawValue)", "allowEdits": false,
            "selectedConversation": "\(owner)", "conversations": [
              {"id": "\(owner)", "title": "Owns watch", "archived": false},
              {"id": "\(other)", "title": "Other thread", "archived": false}
            ]
          }],
          "selectedProject": "\(project)",
          "model": {"provider": "local", "model": "fixture", "endpoint": "http://127.0.0.1:12345/v1", "contextWindow": 8192, "localTools": true}
        }
        """.utf8).write(to: root.appendingPathComponent("workspace.json"))
    }

    var writes: String? { try? String(contentsOf: root.appendingPathComponent("writes"), encoding: .utf8) }

    func phase(_ value: String) throws {
        try value.write(to: root.appendingPathComponent("phase"), atomically: true, encoding: .utf8)
    }

    func open(connect: Bool = true) -> WorkspaceModel {
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let mock = base.appendingPathComponent("scripts/fixtures/github-pr-tools", isDirectory: true)
        let root = self.root
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.pr.fixture",
                                   credentialExists: { _ in true }, readCredential: { _ in self.key },
                                   makeProcess: { _, _ in
            let worker = PullRequestAgentWorker()
            self.workers.append(worker)
            return worker
        }, makeGitHubReader: {
            GitHubReader(directory: $0, environment: ["PATH": mock.path + ":/usr/bin:/bin", "HOME": root.path,
                                                     "PR_FIXTURE_DIR": root.path])
        })
        self.model = model
        if connect {
            model.connect()
            workers.last?.emit(.ready([]))
        }
        return model
    }

    func savedOwner(_ model: WorkspaceModel) -> Conversation? {
        model.workspace.projects.first?.conversations.first { $0.id == owner }
    }

    func close() {
        _ = model?.terminate()
        model = nil
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class PullRequestAgentWorker: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private var commands: [any Encodable] = []
    var prompts: [SendPrompt] { commands.compactMap { $0 as? SendPrompt } }
    var open: OpenConversation? { commands.compactMap { $0 as? OpenConversation }.first }

    func send(_ command: any Encodable) throws { commands.append(command) }
    func close() { onEvent = nil; onClose = nil }
    func emit(_ event: PiEvent) { onEvent?(event) }

    func emitJSON(_ object: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: object)
        emit(try JSONDecoder().decode(PiEvent.self, from: data))
    }

    func start(in model: WorkspaceModel) throws -> SendPrompt {
        model.draft = "Work on the PR"
        model.send()
        return try XCTUnwrap(prompts.last)
    }

    func invoke(_ tool: PullRequestTool, arguments: [String: Any], thread: UUID, prompt: SendPrompt) throws -> UUID {
        let id = UUID()
        let data = try JSONSerialization.data(withJSONObject: arguments)
        try emitJSON(["type": "pullRequestTool", "name": tool.rawValue, "requestID": id.uuidString,
                      "threadID": thread.uuidString, "turnID": prompt.turnID.uuidString,
                      "argumentsJSON": String(decoding: data, as: UTF8.self)])
        return id
    }

    func result(_ id: UUID) -> PullRequestToolResult? {
        commands.compactMap { $0 as? PullRequestToolResult }.first { $0.requestID == id }
    }
}

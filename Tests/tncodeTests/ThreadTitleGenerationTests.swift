import Foundation
import XCTest
@testable import tncode

@MainActor
final class ThreadTitleGenerationTests: XCTestCase {
    func testCadenceUsesConfirmedUserMessagesAndKeepsTheFirstPrompt() async throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { fixture.close(model) }
        try model.saveThreadTitleSettings(.init(enabled: true, interval: 2))

        let chat = fixture.chat
        let first = try chat.submit("First prompt", in: model)
        XCTAssertEqual(model.phase, .running)
        XCTAssertTrue(fixture.writers.isEmpty)
        chat.finish(first)
        let oldest = try await fixture.writer(at: 0)
        XCTAssertEqual(oldest.generation?.messages, ["First prompt"])
        XCTAssertEqual(oldest.generation?.config.model, "chat-model")
        XCTAssertEqual(model.conversation?.title, "First prompt")

        let rejected = try chat.submit("Rejected prompt", in: model)
        chat.finish(rejected, accepted: false)
        chat.finish(try chat.submit("Second prompt", in: model))
        chat.finish(try chat.submit("Third prompt", in: model))
        let newest = try await fixture.writer(at: 1)
        XCTAssertEqual(newest.generation?.messages, ["First prompt", "Second prompt", "Third prompt"])
        await waitUntil { oldest.closed }
        newest.emit(.threadTitle("Current title"))
        await waitUntil { model.conversation?.title == "Current title" }
        oldest.emit(.threadTitle("Stale title"))

        chat.finish(try chat.submit("Fourth prompt", in: model))
        chat.finish(try chat.submit("Fifth prompt", in: model))
        let fifth = try await fixture.writer(at: 2)
        XCTAssertEqual(fifth.generation?.messages, ["First prompt", "Third prompt", "Fourth prompt", "Fifth prompt"])
        XCTAssertEqual(model.conversation?.title, "Current title")
    }

    func testDisabledAndFirstOnlySettingsDoNotGenerateLaterTitles() async throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { fixture.close(model) }
        let chat = fixture.chat
        chat.finish(try chat.submit("Sent before allowing titles", in: model))
        XCTAssertEqual(model.conversation?.title, "Sent before allowing titles")
        try model.saveThreadTitleSettings(.init(enabled: true))
        chat.finish(try chat.submit("A later prompt", in: model))

        model.selectConversation(fixture.otherID, in: fixture.projectID)
        fixture.chat.emit(.ready([]))
        fixture.chat.finish(try fixture.chat.submit("First prompt in a new thread", in: model))
        let writer = try await fixture.writer(at: 0)
        XCTAssertEqual(writer.generation?.messages, ["First prompt in a new thread"])
        writer.emit(.threadTitle("New summary"))
        await waitUntil { model.conversation?.title == "New summary" }
        fixture.chat.finish(try fixture.chat.submit("Second prompt in a new thread", in: model))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(fixture.writers.count, 1)
    }

    func testRenameAndSettingsChangesInvalidatePendingTitles() async throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { fixture.close(model) }
        let writerModel = ModelSettings(provider: .openai, model: "separate-writer")
        let settings = ThreadTitleSettings(enabled: true, interval: 1, model: writerModel)
        try model.saveThreadTitleSettings(settings)
        fixture.chat.finish(try fixture.chat.submit("Initial prompt", in: model))
        let first = try await fixture.writer(at: 0)
        XCTAssertEqual(first.generation?.config, writerModel)
        try model.saveThreadTitleSettings(.init())
        try model.saveThreadTitleSettings(settings)
        await waitUntil { first.closed }
        first.emit(.threadTitle("Old configuration"))
        XCTAssertEqual(model.conversation?.title, "Initial prompt")

        fixture.chat.finish(try fixture.chat.submit("Follow-up", in: model))
        let second = try await fixture.writer(at: 1)
        let threadID = try XCTUnwrap(model.conversation?.id)
        model.renameConversation(threadID, in: fixture.projectID, title: "My title")
        await waitUntil { second.closed }
        second.emit(.threadTitle("Overwritten title"))
        fixture.chat.finish(try fixture.chat.submit("Another prompt", in: model))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(fixture.writers.count, 2)
        XCTAssertEqual(model.conversation?.title, "My title")
    }

    func testLegacyFallbackTitlesResumeOnFutureSends() async throws {
        let first = ChatMessage(id: "before-upgrade", role: .user, text: "Original question")
        let fixture = try Fixture(firstTitle: first.text, otherTitle: "A legacy manual title")
        let model = fixture.open(history: [first])
        defer { fixture.close(model) }
        try model.saveThreadTitleSettings(.init(enabled: true, interval: 1))
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        fixture.chat.open(history: [first])
        fixture.chat.finish(try fixture.chat.submit("Keep the legacy title", in: model))
        XCTAssertEqual(model.conversation?.title, "A legacy manual title")

        model.selectConversation(fixture.firstID, in: fixture.projectID)
        fixture.chat.open(history: [first])
        XCTAssertEqual(fixture.writers.count, 0)
        fixture.chat.finish(try fixture.chat.submit("New request", in: model))
        let writer = try await fixture.writer(at: 0)
        XCTAssertEqual(writer.generation?.messages, ["Original question", "New request"])
    }

    func testQueuedUserMessageUpdatesTheBackgroundThreadAndSkipsTerminalReports() async throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { fixture.close(model) }
        try model.saveThreadTitleSettings(.init(enabled: true, interval: 1))
        let chat = fixture.chat
        let initial = try chat.submit("Start the task", in: model)
        chat.acknowledge(initial)
        let first = try await fixture.writer(at: 0)
        model.draft = "A queued follow-up"
        model.queueDraft()
        model.sendTerminalReport("Build output", to: fixture.firstID)
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        fixture.chat.open()

        chat.finish(initial)
        let queuedWorker = fixture.chat
        queuedWorker.open(history: chat.history)
        let queued = try XCTUnwrap(queuedWorker.prompts.last)
        XCTAssertEqual(queued.text, "A queued follow-up")
        queuedWorker.finish(queued)
        let second = try await fixture.writer(at: 1)
        await waitUntil { first.closed }
        XCTAssertEqual(second.generation?.messages, ["Start the task", "A queued follow-up"])
        let reportWorker = fixture.chat
        reportWorker.open(history: queuedWorker.history)
        let report = try XCTUnwrap(reportWorker.prompts.last)
        XCTAssertEqual(report.text, "Build output")
        reportWorker.finish(report)
        second.emit(.threadTitle("Background title"))
        await waitUntil { model.panelThread(fixture.firstID)?.thread.title == "Background title" }
        XCTAssertEqual(model.conversation?.id, fixture.otherID)
        XCTAssertEqual(model.conversation?.title, "New thread")
        XCTAssertEqual(fixture.writers.count, 2)
    }
}

@MainActor
private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while !condition(), clock.now < deadline { await Task.yield() }
    XCTAssertTrue(condition(), file: file, line: line)
}

@MainActor
private final class Fixture {
    let firstID = UUID()
    let otherID = UUID()
    let projectID = UUID()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("thread-title-tests-\(UUID())")
    private(set) var chat = Connection()
    private(set) var writers: [Connection] = []

    init(firstTitle: String = "New thread", otherTitle: String = "New thread") throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let store = try WorkspaceStore(root: root)
        var project = Project(id: projectID, path: root.path, title: "Fixture")
        project.conversations = [.init(id: firstID, title: firstTitle, isDraft: firstTitle == "New thread"),
                                 .init(id: otherID, title: otherTitle, isDraft: otherTitle == "New thread")]
        project.selectedConversation = firstID
        var workspace = Workspace()
        workspace.projects = [project]
        workspace.selectedProject = projectID
        workspace.model = .init(provider: .local, model: "chat-model")
        try store.save(workspace)
    }

    func open(history: [ChatMessage] = []) -> WorkspaceModel {
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.thread-title.fixture",
                                   credentialExists: { _ in true }, readCredential: { _ in "fixture-key" },
                                   makeProcess: { _, directory in
            let connection = Connection()
            if URL(fileURLWithPath: directory).lastPathComponent.hasPrefix("tncode-thread-title-") {
                self.writers.append(connection)
            } else {
                self.chat = connection
            }
            return connection
        })
        model.connect()
        chat.open(history: history)
        return model
    }

    func writer(at index: Int) async throws -> Connection {
        await waitUntil { self.writers.indices.contains(index) }
        return try XCTUnwrap(writers.indices.contains(index) ? writers[index] : nil)
    }

    func close(_ model: WorkspaceModel) {
        model.terminate()
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private final class Connection: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private(set) var prompts: [SendPrompt] = []
    private(set) var generation: GenerateThreadTitle?
    private(set) var closed = false
    private(set) var history: [ChatMessage] = []

    func send(_ command: any Encodable) throws {
        if let prompt = command as? SendPrompt { prompts.append(prompt) }
        if let generation = command as? GenerateThreadTitle { self.generation = generation }
    }

    func close() { closed = true }

    func emit(_ event: PiEvent) { onEvent?(event) }

    func open(history: [ChatMessage] = []) {
        self.history = history
        emit(.ready(history))
    }

    func submit(_ text: String, in model: WorkspaceModel) throws -> SendPrompt {
        let sent = prompts.count
        model.draft = text
        model.send()
        XCTAssertEqual(prompts.count, sent + 1)
        return try XCTUnwrap(prompts.dropFirst(sent).first)
    }

    func acknowledge(_ prompt: SendPrompt) {
        if !history.contains(where: { $0.id == prompt.turnID.uuidString }) {
            history.append(.init(id: prompt.turnID.uuidString, role: .user, text: prompt.text,
                                 queuedID: prompt.queuedID, submissionID: prompt.submissionID))
        }
        emit(.history(history))
    }

    func finish(_ prompt: SendPrompt, accepted: Bool = true) {
        if accepted { acknowledge(prompt) }
        emit(.finished(turnID: prompt.turnID, history, error: accepted ? nil : "Rejected"))
    }
}

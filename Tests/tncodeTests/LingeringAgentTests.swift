import XCTest
@testable import tncode

/// A thread's agent that still runs background commands or subagents stays open after the thread is left, as T3 Code
/// keeps a thread's session, and closes once that work ends.
@MainActor
final class LingeringAgentTests: XCTestCase {
    private let monitor = AgentBackgroundTask(id: "watch", kind: .monitor, label: "Watch the build")

    func testLeavingAThreadWithNoBackgroundWorkClosesItsAgent() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.open()
        model.connect()
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        XCTAssertTrue(worker.closed)
    }

    func testLeavingAThreadKeepsItsIdleAgentWhileItsMonitorRunsAndOpeningItAgainTakesItOver() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.open()
        let (worker, _) = try runTurnLeavingMonitor(fixture, model)

        model.selectConversation(fixture.otherID, in: fixture.projectID)
        let other = try XCTUnwrap(fixture.workers.last)
        XCTAssertFalse(worker.closed, "the monitor would end with the agent")
        XCTAssertFalse(model.hasBackgroundTurn(fixture.threadID), "no turn runs in the thread")
        XCTAssertEqual(model.agentBackgroundTasks[fixture.threadID], [monitor])
        XCTAssertEqual(model.backgroundTasks(of: fixture.threadID), [], "only the open thread shows its background work")
        other.emit(.ready([]))
        let build = AgentBackgroundTask(id: "build", kind: .command, label: "Build the app")
        worker.emit(.backgroundTasks([monitor, build]))
        XCTAssertEqual(model.agentBackgroundTasks[fixture.threadID], [monitor, build])

        let count = fixture.workers.count
        model.selectConversation(fixture.threadID, in: fixture.projectID)
        XCTAssertEqual(fixture.workers.count, count, "the kept agent opens the thread again")
        XCTAssertTrue(other.closed)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.messages.map(\.text), ["Watch the build", "Watching."])
        XCTAssertEqual(model.backgroundTasks(of: fixture.threadID), [monitor, build])
        model.draft = "Is it done?"
        model.send()
        XCTAssertEqual(worker.prompts.last?.text, "Is it done?")
    }

    func testAKeptAgentClosesOnceItsBackgroundWorkEndsOrItsProcessExits() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.open()
        let (worker, _) = try runTurnLeavingMonitor(fixture, model)
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        worker.emit(.backgroundTasks([]))
        XCTAssertTrue(worker.closed)
        XCTAssertNil(model.agentBackgroundTasks[fixture.threadID])
        let count = fixture.workers.count
        model.selectConversation(fixture.threadID, in: fixture.projectID)
        XCTAssertEqual(fixture.workers.count, count + 1, "the thread opens a new agent")

        let reopened = try XCTUnwrap(fixture.workers.last)
        reopened.emit(.ready([]))
        reopened.emit(.backgroundTasks([monitor]))
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        XCTAssertFalse(reopened.closed)
        let exit = try XCTUnwrap(reopened.onClose)
        exit()
        XCTAssertNil(model.agentBackgroundTasks[fixture.threadID], "its monitor ended with its process")
        XCTAssertEqual(fixture.workers.count, count + 2, "nothing opens in the thread that was left")
    }

    func testAKeptAgentStaysWhileItsSubagentWorks() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.open()
        model.connect()
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        model.draft = "Audit the tests"
        model.send()
        let prompt = try XCTUnwrap(worker.prompts.last)
        worker.emit(.subagent(.init(nativeID: "task-1", status: .running, title: "Audit", startedAt: Date(), stoppable: true)))
        worker.finish(prompt, reply: "Auditing in the background.")
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        XCTAssertFalse(worker.closed)
        let child = try XCTUnwrap(model.providerSubagents(of: fixture.threadID).first)
        XCTAssertEqual(child.providerSubagent?.status, .running, "leaving the thread does not end the subagent")
        XCTAssertTrue(model.canStopProviderSubagent(child.id), "its agent is still here to stop it")

        worker.emit(.subagent(.init(nativeID: "task-1", status: .completed, title: "Audit", completedAt: Date())))
        XCTAssertTrue(worker.closed)
    }

    func testATurnThatEndsInTheBackgroundKeepsItsAgentWhileItsMonitorRuns() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.open()
        let (worker, prompt) = try runTurnLeavingMonitor(fixture, model, finishing: false)
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        XCTAssertTrue(model.hasBackgroundTurn(fixture.threadID))
        worker.finish(prompt, reply: "Watching.")
        XCTAssertFalse(model.hasBackgroundTurn(fixture.threadID))
        XCTAssertFalse(worker.closed, "the monitor outlives the turn")

        let count = fixture.workers.count
        model.selectConversation(fixture.threadID, in: fixture.projectID)
        XCTAssertEqual(fixture.workers.count, count)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.messages.map(\.text), ["Watch the build", "Watching."])
        XCTAssertEqual(model.backgroundTasks(of: fixture.threadID), [monitor])
    }

    func testATurnSentToTheThreadFromThePanelRunsOnItsKeptAgent() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.open()
        let (worker, _) = try runTurnLeavingMonitor(fixture, model)
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        model.loadThreadPanel(fixture.threadID)
        model.editThreadPanelDraft("Is it done?", in: fixture.threadID)
        XCTAssertTrue(model.canSendThreadPanel(fixture.threadID))

        let count = fixture.workers.count
        model.sendThreadPanel(fixture.threadID)
        XCTAssertEqual(fixture.workers.count, count, "a second agent would open the same conversation")
        let prompt = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(prompt.text, "Is it done?")
        XCTAssertTrue(model.hasBackgroundTurn(fixture.threadID))
        worker.finish(prompt, reply: "Not yet.")
        XCTAssertFalse(model.hasBackgroundTurn(fixture.threadID))
        XCTAssertFalse(worker.closed, "the monitor still runs")
        worker.emit(.backgroundTasks([]))
        XCTAssertTrue(worker.closed)
    }

    func testArchivingTheThreadClosesItsKeptAgent() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.open()
        let (worker, _) = try runTurnLeavingMonitor(fixture, model)
        model.selectConversation(fixture.otherID, in: fixture.projectID)
        try model.archiveConversation(fixture.threadID, in: fixture.projectID, archived: true)
        XCTAssertTrue(worker.closed)
        XCTAssertNil(model.agentBackgroundTasks[fixture.threadID])
    }

    /// Opens the first thread and runs a turn that leaves a monitor running, finished unless `finishing` is false.
    private func runTurnLeavingMonitor(_ fixture: Fixture, _ model: WorkspaceModel,
                                       finishing: Bool = true) throws -> (DelegationWorker, SendPrompt) {
        model.connect()
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        model.draft = "Watch the build"
        model.send()
        let prompt = try XCTUnwrap(worker.prompts.last)
        worker.emit(.backgroundTasks([monitor]))
        if finishing { worker.finish(prompt, reply: "Watching.") }
        return (worker, prompt)
    }

    @MainActor final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lingering-agents-\(UUID())")
        let projectID = UUID()
        let threadID = UUID()
        let otherID = UUID()
        var workers: [DelegationWorker] = []
        var model: WorkspaceModel?

        init() throws {
            let checkout = root.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
            var state = Workspace()
            state.welcomeCompleted = true
            state.model = .init(provider: .openai, model: "test-model", thinkingLevel: .high)
            state.projects = [Project(id: projectID, path: checkout.path, title: "Project", permission: .fullAccess,
                                      conversations: [Conversation(id: threadID, title: "Build", isDraft: false),
                                                      Conversation(id: otherID, title: "Other", isDraft: false)],
                                      selectedConversation: threadID)]
            state.selectedProject = projectID
            try WorkspaceStore(root: root).save(state)
        }

        func open() -> WorkspaceModel {
            let model = WorkspaceModel(root: root, keychainService: "dev.tncode.lingering-agents.fixture",
                credentialExists: { _ in true }, readCredential: { _ in "fixture-key" },
                makeProcess: { _, _ in self.make() }, makeAgentProcess: { _, _ in self.make() })
            self.model = model
            return model
        }

        private func make() -> DelegationWorker {
            let worker = DelegationWorker()
            workers.append(worker)
            return worker
        }

        func close() {
            _ = model?.terminate()
            model = nil
            try? FileManager.default.removeItem(at: root)
        }
    }
}

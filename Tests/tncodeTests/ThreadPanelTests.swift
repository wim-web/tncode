import AppKit
import XCTest
@testable import tncode

@MainActor
final class ThreadPanelTests: XCTestCase {
    func testThreadTabsKeepTheirIdentityAndCloseLikeOtherTabs() {
        let first = UUID()
        let second = UUID()
        var panel = WorkspaceRightPanelState()
        panel.show(.changes)
        panel.show(.thread(first))
        panel.show(.thread(first))
        XCTAssertEqual(panel.tabs, [.changes, .thread(first)])
        XCTAssertEqual(panel.visibleTab, .thread(first))
        XCTAssertEqual(WorkspacePanelTab.thread(first).id, "thread-\(first)")
        XCTAssertNotEqual(WorkspacePanelTab.thread(first).id, WorkspacePanelTab.sideChat(first).id)
        XCTAssertEqual(WorkspacePanelTab.thread(first).glyph, .bot)
        XCTAssertEqual(WorkspacePanelTab.thread(first).title, String(localized: "Thread"))

        panel.show(.thread(second))
        panel.close([.thread(second)])
        XCTAssertEqual(panel.tabs, [.changes, .thread(first)])
        XCTAssertEqual(panel.visibleTab, .thread(first))

        // Each thread keeps its own panel: leaving the thread and coming back finds the subagent's tab again.
        let host = UUID()
        var panels: [UUID: WorkspaceRightPanelState] = [host: panel]
        panels[UUID(), default: .init()].show(.files)
        panels[host]?.isOpen = false
        XCTAssertNil(panels[host]?.visibleTab)
        panels[host]?.isOpen = true
        XCTAssertEqual(panels[host]?.visibleTab, .thread(first))

        panel.close(panel.tabs)
        XCTAssertFalse(panel.isOpen)
        XCTAssertTrue(panel.tabs.isEmpty)
    }

    func testTabStatusMarksWorkAndWaiting() {
        XCTAssertNil(PanelTabStatus(nil))
        XCTAssertEqual(PanelTabStatus(.working), .running)
        XCTAssertEqual(PanelTabStatus(.pendingApproval), .needsApproval)
        XCTAssertEqual(PanelTabStatus(.awaitingInput), .needsInput)
    }

    func testOpenTargetFollowsTheSettingFlipsForCommandAndMiddleClicksAndKeepsTheCurrentThread() throws {
        for setting in SideThreadOpenTarget.allCases {
            XCTAssertEqual(SideThreadOpenTarget.resolve(setting, flipped: false, targetIsCurrent: false), setting)
            XCTAssertEqual(SideThreadOpenTarget.resolve(setting, flipped: true, targetIsCurrent: false), setting.alternate)
            XCTAssertEqual(SideThreadOpenTarget.resolve(setting, flipped: false, targetIsCurrent: true), .main)
            XCTAssertEqual(SideThreadOpenTarget.resolve(setting, flipped: true, targetIsCurrent: true), .main)
        }
        XCTAssertEqual(SideThreadOpenTarget.panel.alternate, .main)
        XCTAssertEqual(SideThreadOpenTarget.main.alternate, .panel)

        func click(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        }
        XCTAssertFalse(SideThreadOpenTarget.flips(nil))
        XCTAssertFalse(SideThreadOpenTarget.flips(click(.leftMouseUp, [])))
        XCTAssertFalse(SideThreadOpenTarget.flips(click(.leftMouseUp, .control)))
        XCTAssertTrue(SideThreadOpenTarget.flips(click(.leftMouseUp, .command)))
        XCTAssertTrue(SideThreadOpenTarget.flips(click(.leftMouseDown, [.command, .shift])))
        let middle = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .otherMouseUp,
                                           mouseCursorPosition: .zero, mouseButton: .center))
        XCTAssertTrue(SideThreadOpenTarget.flips(NSEvent(cgEvent: middle)))
        let back = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .otherMouseUp,
                                         mouseCursorPosition: .zero, mouseButton: CGMouseButton(rawValue: 3)!))
        XCTAssertFalse(SideThreadOpenTarget.flips(NSEvent(cgEvent: back)))
    }

    func testOpenTargetSettingDefaultsToTheSidePanelResetsAndIsSearchable() throws {
        XCTAssertEqual(SideThreadOpenTarget.key, "chat.sideThreadOpenTarget")
        XCTAssertEqual(SideThreadOpenTarget.initial, .panel)
        // T3 Code's stored values.
        XCTAssertEqual(SideThreadOpenTarget.allCases.map(\.rawValue), ["panel", "main"])
        XCTAssertEqual(SideThreadOpenTarget.panel.title, String(localized: "Side panel"))
        XCTAssertEqual(SideThreadOpenTarget.main.title, String(localized: "Main view"))
        XCTAssertNotEqual(SideThreadOpenTarget.panel.description, SideThreadOpenTarget.main.description)

        let suite = "thread-panel-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stored = { SideThreadOpenTarget(rawValue: defaults.string(forKey: SideThreadOpenTarget.key) ?? "") }
        XCTAssertNil(stored())
        defaults.set(SideThreadOpenTarget.main.rawValue, forKey: SideThreadOpenTarget.key)
        XCTAssertEqual(stored(), .main)
        XCTAssertNotEqual(stored() ?? .initial, .initial)
        defaults.set(SideThreadOpenTarget.initial.rawValue, forKey: SideThreadOpenTarget.key)
        XCTAssertEqual(stored(), .initial)

        var search = SettingsSearch()
        search.query = "subagents"
        let results = search.results(available: .init(hasProjectScope: false, usesCustomSearch: false))
        XCTAssertEqual(results.first?.anchor, .sideThreadOpenTarget)
        XCTAssertEqual(results.first?.page, .chat)
    }

    func testFooterIsReadOnlyOnlyForAProvidersOwnSubagent() {
        var thread = Conversation(id: UUID(), title: "Child")
        XCTAssertEqual(ThreadPanelFooter(thread), .composer)
        thread.providerSubagent = .init(parentThreadID: UUID(), model: "sonnet", effort: "high")
        XCTAssertEqual(ThreadPanelFooter(thread), .readOnly)
    }

    func testPanelTypingAndStreamingInSideChat() async throws {
        let fixture = try Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        model.connect()
        let parent = try XCTUnwrap(fixture.workers.last)
        parent.emit(.ready([.init(id: "user", role: .user, text: "Original question")]))
        model.startSideChat(in: fixture.parentID)
        let scope = try XCTUnwrap(model.sideChatToOpen?.scope)
        let session = try XCTUnwrap(model.sideChatSession(scope))
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))

        let question = "Check the reply"
        var workspaceChanges = 0
        let workspaceObservation = model.objectWillChange.sink { workspaceChanges += 1 }
        var workspacePublications = 0
        let workspaceValues = model.$workspace.dropFirst().sink { _ in workspacePublications += 1 }
        var paneChanges = 0
        let paneObservation = session.objectWillChange.sink { paneChanges += 1 }
        defer {
            workspaceObservation.cancel()
            workspaceValues.cancel()
            paneObservation.cancel()
        }
        for length in 1...question.count {
            model.editSideChat(String(question.prefix(length)), in: scope)
        }
        XCTAssertEqual(workspaceChanges, 0, "Editing the side chat should update only its own Send button.")
        XCTAssertEqual(paneChanges, 1, "Send becomes available on the first character.")
        try await Task.sleep(for: .milliseconds(700))
        let saved = try fixture.saved()
        let chat = try XCTUnwrap(saved.activeProject?.conversations.first { $0.id == scope.parentID }?.sideChats?.first)
        XCTAssertEqual(chat.draft, question)
        XCTAssertEqual(workspacePublications, 0, "Saving an already visible draft should not republish the workspace.")
        model.sendSideChat(scope)
        XCTAssertEqual(worker.prompts.last?.text, question)

        paneChanges = 0
        for length in 1...question.count {
            worker.emit(.partial(String(question.prefix(length))))
        }
        XCTAssertEqual(session.stream.partial, question)
        XCTAssertEqual(paneChanges, 0, "Only the streaming reply and selection surface need the chunks.")
    }

    func testPanelTypingAndStreamingInBackgroundThread() async throws {
        let fixture = try Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        model.loadThreadPanel(fixture.childID)
        let session = try XCTUnwrap(model.threadPanelSession(fixture.childID))
        let question = "Check the reply"
        var workspacePublications = 0
        let workspaceValues = model.$workspace.dropFirst().sink { _ in workspacePublications += 1 }
        defer { workspaceValues.cancel() }
        for length in 1...question.count {
            model.editThreadPanelDraft(String(question.prefix(length)), in: fixture.childID)
        }
        XCTAssertTrue(model.canSendThreadPanel(fixture.childID))
        try await Task.sleep(for: .milliseconds(700))
        let saved = try fixture.saved()
        XCTAssertEqual(saved.activeProject?.conversations.first { $0.id == fixture.childID }?.composerText, question)
        XCTAssertEqual(workspacePublications, 0, "Saving an already visible draft should not republish the workspace.")
        model.sendThreadPanel(fixture.childID)
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready(session.messages))
        XCTAssertEqual(worker.prompts.last?.text, question)

        var paneChanges = 0
        let paneObservation = session.objectWillChange.sink { paneChanges += 1 }
        defer { paneObservation.cancel() }
        for length in 1...question.count {
            worker.emit(.partial(String(question.prefix(length))))
        }
        XCTAssertEqual(session.stream.partial, question)
        XCTAssertEqual(paneChanges, 0, "Only the streaming reply and selection surface need the chunks.")
    }

    func testPanelDraftPublishesItsSidebarTitleAfterTypingPauses() async throws {
        let fixture = try Fixture(status: .completed, childIsDraft: true)
        defer { fixture.close() }
        let model = fixture.open()
        model.loadThreadPanel(fixture.childID)
        var titles: [String] = []
        let observation = model.$workspace.dropFirst().sink { workspace in
            if let child = workspace.activeProject?.conversations.first(where: { $0.id == fixture.childID }) {
                titles.append(child.sidebarDraftTitle)
            }
        }
        defer { observation.cancel() }
        model.editThreadPanelDraft("A", in: fixture.childID)
        model.editThreadPanelDraft("Another question", in: fixture.childID)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(titles, ["Another question"])
    }

    func testPanelStreamsTheSubagentsTurnAndSendsFromItsComposerWithoutWakingTheParent() async throws {
        let fixture = try Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let parent = try XCTUnwrap(model.subagentParent(of: fixture.childID))
        XCTAssertEqual(parent.threadID, fixture.parentID)
        XCTAssertEqual(model.panelThread(fixture.childID)?.thread.title, "Read source")

        model.loadThreadPanel(fixture.childID)
        let session = try XCTUnwrap(model.threadPanelSession(fixture.childID))
        XCTAssertEqual(session.messages.map(\.text), ["Read the file", "It says base."])
        XCTAssertEqual(session.phase, .ready)
        XCTAssertFalse(model.canSendThreadPanel(fixture.childID))

        model.editThreadPanelDraft("Check again", in: fixture.childID)
        XCTAssertEqual(model.panelThread(fixture.childID)?.thread.composerText, "Check again")
        XCTAssertTrue(model.canSendThreadPanel(fixture.childID))
        var submitted: [UUID] = []
        let observation = model.composerDidSubmit.sink { submitted.append($0) }
        defer { observation.cancel() }
        let before = fixture.workers.count
        model.sendThreadPanel(fixture.childID)
        XCTAssertEqual(fixture.workers.count, before + 1)
        let worker = try XCTUnwrap(fixture.workers.last)
        XCTAssertEqual(worker.open?.threadID, fixture.childID.uuidString)
        XCTAssertNil(model.panelThread(fixture.childID)?.thread.composerText)
        XCTAssertEqual(session.phase, .connecting)
        XCTAssertEqual(PanelTabStatus(model.turnStatus(of: fixture.childID)), .running)

        worker.history = session.messages
        worker.emit(.ready(worker.history))
        let prompt = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(prompt.text, "Check again")
        XCTAssertEqual(submitted, [fixture.childID])
        XCTAssertEqual(session.phase, .running)
        worker.emit(.partial("Still base"))
        XCTAssertEqual(session.stream.partial, "Still base")

        let approval = ToolApproval(requestID: "approval", threadID: fixture.childID, turnID: prompt.turnID,
                                    tool: "bash", details: "ls")
        worker.emit(.toolApproval(approval))
        XCTAssertEqual(session.approval?.requestID, "approval")
        XCTAssertEqual(PanelTabStatus(model.turnStatus(of: fixture.childID)), .needsApproval)
        model.respondThreadPanel(approval, decision: .approve)
        XCTAssertNil(session.approval)
        XCTAssertEqual(PanelTabStatus(model.turnStatus(of: fixture.childID)), .running)

        worker.finish(prompt, reply: "Still base.")
        XCTAssertEqual(session.phase, .ready)
        XCTAssertEqual(session.stream.partial, "")
        XCTAssertEqual(session.messages.last?.text, "Still base.")
        XCTAssertNil(model.turnStatus(of: fixture.childID))
        // The settled task is not reopened, and its parent is not woken for a reply it already has.
        XCTAssertEqual(model.delegatedTasks(for: fixture.parentID).first?.status, .completed)
        XCTAssertEqual(fixture.workers.count, before + 1)

        model.releaseThreadPanel(fixture.childID)
        XCTAssertNil(model.threadPanelSession(fixture.childID))
    }

    func testTurnTheMainViewLeftRunningKeepsStreamingInThePanel() throws {
        let fixture = try Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        model.selectConversation(fixture.childID, in: fixture.projectID)
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        model.draft = "Keep going"
        model.send()
        let prompt = try XCTUnwrap(worker.prompts.last)
        model.loadThreadPanel(fixture.childID)
        let session = try XCTUnwrap(model.threadPanelSession(fixture.childID))
        XCTAssertEqual(session.phase, .running)

        model.selectConversation(fixture.parentID, in: fixture.projectID)
        XCTAssertEqual(model.conversation?.id, fixture.parentID)
        XCTAssertEqual(session.phase, .running)
        worker.emit(.partial("Going"))
        XCTAssertEqual(session.stream.partial, "Going")
        worker.finish(prompt, reply: "Done.")
        XCTAssertEqual(session.phase, .ready)
        XCTAssertEqual(session.messages.last?.text, "Done.")
    }

    func testPanelComposerWaitsWhileTheDelegatedTaskIsAtWorkAndStopsItThroughTheTask() throws {
        let fixture = try Fixture(status: .running)
        defer { fixture.close() }
        let model = fixture.open()
        model.loadThreadPanel(fixture.childID)
        model.editThreadPanelDraft("Check again", in: fixture.childID)
        XCTAssertTrue(model.canEditThreadPanel(fixture.childID))
        XCTAssertFalse(model.canSendThreadPanel(fixture.childID))
        model.stopThreadPanel(fixture.childID)
        XCTAssertNotNil(model.delegatedTasks(for: fixture.parentID).first?.cancelRequestedAt)
    }

    func testMissingThreadHasNoPanelSession() throws {
        let fixture = try Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let missing = UUID()
        model.loadThreadPanel(missing)
        XCTAssertNil(model.panelThread(missing))
        XCTAssertNil(model.threadPanelSession(missing))
    }

    func testRevisitingIdleTabUpdatesReplacedAndEditedSnapshotsAndRetainsLastReadableHistory() throws {
        let fixture = try Fixture(status: .completed)
        defer { fixture.close() }
        let model = fixture.open()
        let id = fixture.childID
        let folder = WorkspaceStore.historyComponents(project: fixture.projectID, conversation: id)
            .reduce(fixture.root) { $0.appendingPathComponent($1, isDirectory: true) }
        let file = folder.appendingPathComponent(TranscriptSnapshot.fileName)
        model.loadThreadPanel(id)
        let session = try XCTUnwrap(model.threadPanelSession(id))
        XCTAssertEqual(session.messages.last?.text, "It says base.")

        var revision: FileContentRevision?
        XCTAssertEqual(TranscriptSnapshot.loadIfChanged(threadID: id, from: folder, since: &revision), session.messages)
        XCTAssertNil(TranscriptSnapshot.loadIfChanged(threadID: id, from: folder, since: &revision))

        let replaced = [ChatMessage(id: "reply", role: .assistant, text: "First")]
        TranscriptSnapshot.save(replaced, threadID: id, in: folder)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: file.path)
        model.loadThreadPanel(id)
        XCTAssertEqual(session.messages, replaced)

        let edited = [ChatMessage(id: "reply", role: .assistant, text: "Again")]
        let data = try JSONEncoder().encode(TranscriptSnapshot(threadID: id, messages: edited))
        try data.write(to: file)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: file.path)
        model.loadThreadPanel(id)
        XCTAssertEqual(session.messages, edited)

        session.apply(.init(phase: .ready, messages: replaced))
        model.loadThreadPanel(id)
        XCTAssertEqual(session.messages, edited)

        TranscriptSnapshot.save([], threadID: id, in: folder)
        model.loadThreadPanel(id)
        XCTAssertEqual(session.messages, edited)
        TranscriptSnapshot.save(replaced, threadID: id, in: folder)
        model.loadThreadPanel(id)
        XCTAssertEqual(session.messages, replaced)
    }

    @MainActor final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("thread-panel-\(UUID())")
        let projectID = UUID()
        let parentID = UUID()
        let childID = UUID()
        var workers: [DelegationWorker] = []
        var model: WorkspaceModel?

        init(status: DelegatedTaskStatus, childIsDraft: Bool = false) throws {
            let checkout = root.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
            let childModel = ModelSettings(provider: .openai, model: "test-child")
            var state = Workspace()
            state.welcomeCompleted = true
            state.model = .init(provider: .openai, model: "test-parent")
            state.projects = [Project(id: projectID, path: checkout.path, title: "Project", permission: .fullAccess,
                conversations: [Conversation(id: parentID, title: "Parent", isDraft: false),
                                Conversation(id: childID, title: "Read source", isDraft: childIsDraft,
                                             modelSelection: childModel, historyModel: childModel,
                                             delegatedPermission: .fullAccess)],
                selectedConversation: parentID)]
            state.selectedProject = projectID
            var task = DelegatedTask(id: UUID(), projectID: projectID, parentThreadID: parentID, parentTurnID: UUID(),
                                     childThreadID: childID, clientRequestID: nil, title: "Read source", role: nil,
                                     model: childModel, permission: .fullAccess, isolation: .shared,
                                     createdAt: Date(), sourceDirectory: nil)
            task.status = status
            task.runID = UUID()
            task.startedAt = Date()
            if status.isTerminal {
                task.completedAt = Date()
                task.deliveredAt = Date()
                task.summary = "It says base."
            }
            state.delegatedTasks = [task]
            let store = try WorkspaceStore(root: root)
            try store.save(state)
            let history = store.history(project: projectID, conversation: childID)
            try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
            TranscriptSnapshot.save([.init(id: "user", role: .user, text: "Read the file"),
                                     .init(id: "reply", role: .assistant, text: "It says base.")],
                                    threadID: childID, in: history)
        }

        func saved() throws -> Workspace {
            try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: root.appending(path: WorkspaceStore.indexName)))
        }

        func open() -> WorkspaceModel {
            let model = WorkspaceModel(root: root, keychainService: "dev.tncode.thread-panel.fixture",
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

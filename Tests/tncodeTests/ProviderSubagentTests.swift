import XCTest
@testable import tncode

@MainActor
final class ProviderSubagentTests: XCTestCase {
    func testChildThreadTitlesFollowT3() {
        typealias Record = Conversation.ProviderSubagent
        XCTAssertEqual(Record.threadTitle(title: " Explore the repo ", prompt: "Long prompt", parentTitle: "Parent", ordinal: 1),
                       "Explore the repo")
        let exact = String(repeating: "a", count: 72)
        XCTAssertEqual(Record.threadTitle(title: nil, prompt: exact, parentTitle: "Parent", ordinal: 1), exact)
        let long = String(repeating: "b", count: 73)
        XCTAssertEqual(Record.threadTitle(title: "  ", prompt: long, parentTitle: "Parent", ordinal: 1),
                       String(repeating: "b", count: 69) + "...")
        XCTAssertEqual(Record.threadTitle(title: nil, prompt: "Find\n\n  every   caller", parentTitle: "Parent", ordinal: 1),
                       "Find every caller")
        // A character that would be cut in half stays whole, as T3 Code keeps surrogate pairs together.
        let emoji = String(repeating: "c", count: 68) + "😀" + "dddd"
        XCTAssertEqual(Record.threadTitle(title: nil, prompt: emoji, parentTitle: "Parent", ordinal: 1),
                       String(repeating: "c", count: 68) + "...")
        XCTAssertEqual(Record.threadTitle(title: nil, prompt: nil, parentTitle: "Fix the build", ordinal: 2),
                       String(localized: "Fix the build subagent 2"))
    }

    func testWorkerEventsDecodeWithMillisecondTimes() throws {
        let decode = { (json: String) in try JSONDecoder().decode(PiEvent.self, from: Data(json.utf8)) }
        guard case .subagent(let update) = try decode("""
            {"type":"subagent","nativeId":"task-1","status":"running","title":"Explore","prompt":"Map","model":"claude-sonnet-5-5",
             "effort":"low","progress":"Reading","startedAt":1700000000500,"stoppable":true}
            """) else { return XCTFail("not a subagent") }
        XCTAssertEqual(update, ProviderSubagentUpdate(nativeID: "task-1", status: .running, title: "Explore", prompt: "Map",
                                                      model: "claude-sonnet-5-5", effort: "low", progress: "Reading",
                                                      startedAt: Date(timeIntervalSince1970: 1_700_000_000.5), stoppable: true))
        guard case .subagentMessage(let message) = try decode("""
            {"type":"subagentMessage","nativeId":"task-1","id":"prompt:0","role":"user","text":"Map"}
            """) else { return XCTFail("not a message") }
        XCTAssertEqual(message, ProviderSubagentMessage(nativeID: "task-1", id: "prompt:0", role: .user, text: "Map"))
        guard case .subagentActivity(let nativeID, let text) = try decode("""
            {"type":"subagentActivity","nativeId":"task-1","text":"rg open"}
            """) else { return XCTFail("not activity") }
        XCTAssertEqual(nativeID, "task-1")
        XCTAssertEqual(text, "rg open")
        // A kind of background task a later version adds leaves out that task, not the list.
        guard case .backgroundTasks(let tasks) = try decode("""
            {"type":"backgroundTasks","tasks":[{"id":"build","kind":"command","label":"Build the app","startedAt":1700000000500,
             "command":"npm run build","outputFile":"/tmp/claude-501/p/s/tasks/build.output"},
             {"id":"watch","kind":"monitor","label":"","command":"","outputFile":"watch.output"},
             {"id":"serve","kind":"command","label":"serve","outputFile":"/etc/passwd"},
             {"id":"next","kind":"workflow","label":"Spec"}]}
            """) else { return XCTFail("not background tasks") }
        XCTAssertEqual(tasks, [
            AgentBackgroundTask(id: "build", kind: .command, label: "Build the app",
                                startedAt: Date(timeIntervalSince1970: 1_700_000_000.5), command: "npm run build",
                                outputFile: "/tmp/claude-501/p/s/tasks/build.output"),
            AgentBackgroundTask(id: "watch", kind: .monitor, label: ""),
            AgentBackgroundTask(id: "serve", kind: .command, label: "serve"),
        ])
        guard case .backgroundWorkStopFailed = try decode(#"{"type":"backgroundWorkStopFailed"}"#) else {
            return XCTFail("not a failed stop")
        }
        // A status a later version adds reads as interrupted rather than failing the workspace.
        let record = try JSONDecoder().decode(Conversation.ProviderSubagent.self, from: Data("""
            {"parentThreadID":"\(UUID().uuidString)","status":"hibernating"}
            """.utf8))
        XCTAssertEqual(record.status, .interrupted)
    }

    func testTimelineSummarySnippetsAndElapsedFollowT3() {
        XCTAssertEqual(SubagentTimeline.summary([.running, .pending, .completed]), "2 working · 1 done")
        XCTAssertEqual(SubagentTimeline.summary([.failed, .cancelled, .interrupted, .idle, .completed]),
                       "1 done · 1 failed · 2 stopped · 1 idle")
        XCTAssertTrue(SubagentTimeline.isActive([.completed, .waiting]))
        XCTAssertFalse(SubagentTimeline.isActive([.completed, .failed]))
        XCTAssertEqual(SubagentTimeline.label(.pending), "Queued")
        XCTAssertEqual(SubagentTimeline.label(.idle), "Idle · resumable")
        XCTAssertEqual(SubagentTimeline.label(.interrupted), "Stopped")

        XCTAssertEqual(SubagentTimeline.snippet("- See [the docs](https://example.com/a_(b)) and `open()`\n* done"),
                       "See the docs and open() done")
        XCTAssertNil(SubagentTimeline.snippet("Child task ended with status failed."))
        XCTAssertNil(SubagentTimeline.snippet(" \n "))
        let started = Date(timeIntervalSince1970: 1_000)
        let working = SubagentTimelineItem(id: "a", title: "A", provider: .claude, status: .running, progress: "Reading x",
                                           result: "Old", startedAt: started)
        let done = SubagentTimelineItem(id: "b", title: "B", provider: nil, status: .completed, progress: "Reading y",
                                        result: "Found it", startedAt: started.addingTimeInterval(5),
                                        completedAt: started.addingTimeInterval(65))
        XCTAssertEqual(SubagentTimeline.line(working), "Reading x")
        XCTAssertEqual(SubagentTimeline.line(done), "Found it")
        let now = started.addingTimeInterval(100)
        XCTAssertEqual(SubagentTimeline.groupElapsed([working, done], now: now), 100)
        let finished = SubagentTimelineItem(id: "a", title: "A", provider: nil, status: .failed, startedAt: started,
                                            completedAt: started.addingTimeInterval(80))
        XCTAssertEqual(SubagentTimeline.groupElapsed([finished, done], now: now), 80)
        XCTAssertEqual(SubagentTimeline.elapsed(status: .completed, startedAt: done.startedAt,
                                                completedAt: done.completedAt, now: now), 60)
    }

    func testStaleWorkingSubagentsAreInterruptedOnLaunch() {
        var workspace = Workspace()
        let parent = UUID()
        var working = Conversation(id: UUID(), title: "A")
        working.providerSubagent = .init(parentThreadID: parent, nativeID: "a", status: .running)
        var done = Conversation(id: UUID(), title: "B")
        done.providerSubagent = .init(parentThreadID: parent, nativeID: "b", status: .completed)
        workspace.projects = [Project(id: UUID(), path: "/p", title: "P", conversations: [working, done])]
        XCTAssertTrue(workspace.settleStaleProviderSubagents())
        XCTAssertEqual(workspace.projects[0].conversations.map { $0.providerSubagent?.status }, [.interrupted, .completed])
        XCTAssertFalse(workspace.settleStaleProviderSubagents())
    }

    func testBackgroundWorkTitleNamesOneTaskOrCountsThemByKindAsT3() {
        let one = Conversation(id: UUID(), title: "Subagent: Explore the repo")
        let build = AgentBackgroundTask(id: "build", kind: .command, label: "Build the app")
        let unnamed = AgentBackgroundTask(id: "shell", kind: .command, label: " ")
        let watch = AgentBackgroundTask(id: "watch", kind: .monitor, label: "tail -f\nserver.log")
        let title = WorkspaceView.backgroundWorkTitle
        // A subagent is waited on, a command or monitor is not (T3 Code's isAwaitedWork).
        XCTAssertEqual(title([one], []), "Waiting · Explore the repo")
        XCTAssertEqual(title([Conversation(id: UUID(), title: "Subagent: ")], []), "Waiting on a subagent")
        XCTAssertEqual(title([one, one], []), "Waiting on 2 subagents")
        XCTAssertEqual(title([], [build]), "Running · Build the app")
        XCTAssertEqual(title([], [unnamed]), "Running a command")
        XCTAssertEqual(title([], [watch]), "Running · tail -f server.log")
        XCTAssertEqual(title([], [AgentBackgroundTask(id: "m", kind: .monitor, label: "")]), "Running a monitor")
        XCTAssertEqual(title([], [build, unnamed]), "Running 2 commands")
        XCTAssertEqual(title([], [build, watch]), "Running 1 command and 1 monitor")
        XCTAssertEqual(title([one], [build, unnamed, watch]), "Waiting on 1 subagent, 2 commands and 1 monitor")
    }

    func testBackgroundWorkDescriptionShowsWhatItsSubagentsDoElseEveryName() {
        let explore = Conversation(id: UUID(), title: "Subagent: Explore the repo")
        let audit = Conversation(id: UUID(), title: "Subagent: Audit the tests")
        let build = AgentBackgroundTask(id: "build", kind: .command, label: "Build the app")
        let shell = AgentBackgroundTask(id: "shell", kind: .command, label: "", command: "make")
        let describe = WorkspaceView.backgroundWorkDescription
        XCTAssertNil(describe([], [build], { _ in nil }), "a command has no activity")
        XCTAssertEqual(describe([explore], [], { _ in "Reading\n  README.md" }), "Reading README.md")
        XCTAssertEqual(describe([explore, audit], [build], { $0.id == explore.id ? "Reading" : nil }),
                       "Explore the repo: Reading")
        XCTAssertEqual(describe([explore], [build, shell], { _ in nil }), "Explore the repo, Build the app, Command")
    }

    func testBackgroundWorkDetailsTitleEachShellByItsDescriptionElseCommandElseItsKind() {
        let title = BackgroundWorkDetailsCard.taskTitle
        XCTAssertEqual(title(AgentBackgroundTask(id: "a", kind: .command, label: "Build the app", command: "npm run build")),
                       "Build the app")
        XCTAssertEqual(title(AgentBackgroundTask(id: "b", kind: .command, label: "npm run build", command: "npm run build")),
                       "Command")
        XCTAssertEqual(title(AgentBackgroundTask(id: "c", kind: .monitor, label: "")), "monitor")
        XCTAssertEqual(title(AgentBackgroundTask(id: "d", kind: .command, label: " ")), "command")
        XCTAssertEqual(BackgroundWorkDetailsCard.subagentTitle(Conversation(id: UUID(), title: "Subagent: Explore")), "Explore")
    }

    func testABackgroundShellsOutputShowsItsLastLinesAsATerminalLeavesThem() throws {
        XCTAssertEqual(BackgroundTaskOutput.displayed("\u{1B}[32mok\u{1B}[0m\r\nstep 1\rstep 2\n\u{1B}]0;title\u{07}done\n\n"),
                       "ok\nstep 2\ndone")
        let many = (1...500).map { "line \($0)" }.joined(separator: "\n")
        let shown = BackgroundTaskOutput.displayed(many).split(separator: "\n")
        XCTAssertEqual(shown.count, BackgroundTaskOutput.lineLimit)
        XCTAssertEqual(shown.last, "line 500")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("background-output-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("task.output")
        // A file larger than what is read starts at its next whole line.
        let big = String(repeating: "x", count: BackgroundTaskOutput.readLimit) + "\ncut\nlast line\n"
        try Data(big.utf8).write(to: file)
        XCTAssertEqual(BackgroundTaskOutput.tail(of: file.path), "cut\nlast line")
        XCTAssertNil(BackgroundTaskOutput.tail(of: folder.appendingPathComponent("missing.output").path))
        XCTAssertNil(BackgroundTaskOutput.tail(of: "/etc/hosts"), "only a task's output file is read")
    }

    func testStopEndsTheOpenThreadsBackgroundWorkDuringAndBetweenTurnsAndSaysWhenItCouldNot() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.open()
        model.connect()
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        model.draft = "Watch the logs"
        model.send()
        let prompt = try XCTUnwrap(worker.prompts.last)
        let watch = AgentBackgroundTask(id: "watch", kind: .monitor, label: "tail -f server.log")
        worker.emit(.backgroundTasks([watch]))
        XCTAssertTrue(model.canStopBackgroundWork(of: fixture.parentID),
                      "Stop works while the turn that started the work still runs")

        model.stopBackgroundWork(of: fixture.parentID)
        XCTAssertEqual(worker.backgroundStops, 1)
        XCTAssertTrue(model.isStoppingBackgroundWork(of: fixture.parentID))
        XCTAssertFalse(model.canStopBackgroundWork(of: fixture.parentID))
        model.stopBackgroundWork(of: fixture.parentID)
        XCTAssertEqual(worker.backgroundStops, 1, "one Stop at a time")
        worker.emit(.backgroundTasks([]))
        XCTAssertFalse(model.isStoppingBackgroundWork(of: fixture.parentID))
        XCTAssertFalse(model.canStopBackgroundWork(of: fixture.parentID), "nothing is left to stop")

        // A shell the agent starts again is a new task, so the first Stop's 10-second pause does not hold it.
        let watchAgain = AgentBackgroundTask(id: "watch-again", kind: .monitor, label: "tail -f server.log")
        worker.emit(.backgroundTasks([watchAgain]))
        worker.finish(prompt, reply: "Watching.")
        XCTAssertTrue(model.canStopBackgroundWork(of: fixture.parentID), "Stop still works between turns")
        model.stopBackgroundWork(of: fixture.parentID)
        XCTAssertEqual(worker.backgroundStops, 2)
        worker.emit(.backgroundTasks([]))
        XCTAssertFalse(model.isStoppingBackgroundWork(of: fixture.parentID))

        let watchThird = AgentBackgroundTask(id: "watch-third", kind: .monitor, label: "tail -f server.log")
        worker.emit(.backgroundTasks([watchThird]))
        model.stopBackgroundWork(of: fixture.parentID)
        XCTAssertEqual(worker.backgroundStops, 3)
        worker.emit(.backgroundWorkStopFailed)
        XCTAssertEqual(model.error, String(localized: "Failed to stop background work."))
        XCTAssertFalse(model.isStoppingBackgroundWork(of: fixture.parentID))
        XCTAssertTrue(model.canStopBackgroundWork(of: fixture.parentID), "Stop can be pressed again")
    }

    func testAThreadWaitsOnItsAgentsSubagentsOnceItsTurnEnds() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.open()
        model.connect()
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        model.draft = "Audit"
        model.send()
        let prompt = try XCTUnwrap(worker.prompts.last)
        XCTAssertFalse(model.isWaitingOnBackgroundWork(fixture.parentID))
        worker.emit(.subagent(.init(nativeID: "task-1", status: .running, title: "Audit", startedAt: Date(), stoppable: true)))
        XCTAssertTrue(model.isWaitingOnBackgroundWork(fixture.parentID))
        worker.finish(prompt, reply: "Auditing.")
        let state = SidebarRowState(turn: model.sidebarTurnStatus(of: fixture.parentID), result: nil, worktreeLaunch: nil,
                                    woke: false, waiting: model.isWaitingOnBackgroundWork(fixture.parentID))
        XCTAssertEqual(state.status, .waiting)
        XCTAssertEqual(state.badge, .waiting)
        XCTAssertTrue(model.canStopBackgroundWork(of: fixture.parentID), "Stop ends a subagent too")
        worker.emit(.subagent(.init(nativeID: "task-1", status: .completed, title: "Audit", completedAt: Date())))
        XCTAssertFalse(model.isWaitingOnBackgroundWork(fixture.parentID))
    }

    func testTheAgentsBackgroundShellsShowForItsThreadUntilItsAgentGoesAway() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.open()
        model.connect()
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        model.draft = "Build it"
        model.send()
        let prompt = try XCTUnwrap(worker.prompts.last)
        let build = AgentBackgroundTask(id: "build", kind: .command, label: "Build the app")
        worker.emit(.backgroundTasks([build]))
        XCTAssertEqual(model.backgroundTasks(of: fixture.parentID), [build])
        worker.finish(prompt, reply: "Building.")
        XCTAssertEqual(model.backgroundTasks(of: fixture.parentID), [build], "a shell outlives the turn that started it")
        worker.emit(.backgroundTasks([]))
        XCTAssertEqual(model.backgroundTasks(of: fixture.parentID), [])
        worker.emit(.backgroundTasks([build]))
        model.shutdown()
        XCTAssertNil(model.agentBackgroundTasks[fixture.parentID], "its shells end with the agent")
    }

    func testAgentSubagentsBecomePersistedReadOnlyChildThreadsInLineageAndPanel() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.open()
        model.connect()
        let worker = try XCTUnwrap(fixture.workers.last)
        worker.emit(.ready([]))
        model.draft = "Delegate the audit"
        model.send()
        let prompt = try XCTUnwrap(worker.prompts.last)
        let user = ChatMessage(id: "user-1", role: .user, text: "Delegate the audit")
        worker.emit(.history([user]))

        worker.emit(.subagent(.init(nativeID: "task-1", status: .running, title: "Audit the tests", prompt: "Audit them",
                                    model: "claude-sonnet-5-5", effort: "low", startedAt: Date(), stoppable: true)))
        let child = try XCTUnwrap(model.providerSubagents(of: fixture.parentID).first)
        XCTAssertEqual(child.title, "Audit the tests")
        XCTAssertEqual(child.providerSubagent?.parentMessageID, "user-1")
        XCTAssertEqual(child.providerSubagent?.status, .running)
        XCTAssertEqual(child.providerSubagent?.effortLabel, String(localized: "Low"))
        XCTAssertNil(child.modelSelection?.thinkingLevel, "the parent's effort does not carry over")
        XCTAssertFalse(model.sidebarThreads.contains { $0.id == child.id }, "T3 Code lists no subagent in the sidebar")
        XCTAssertTrue(model.sidebarThreads.contains { $0.id == fixture.parentID })
        XCTAssertEqual(PanelTabStatus(model.turnStatus(of: child.id)), .running)
        XCTAssertEqual(model.subagentsAwaited(in: fixture.parentID), 1)
        XCTAssertEqual(model.runningSubagentCount(of: fixture.parentID), 1, "the parent's sidebar row counts it")
        XCTAssertEqual(model.runningSubagentCount(of: child.id), 0)
        XCTAssertEqual(model.subagentParent(of: child.id)?.threadID, fixture.parentID)
        XCTAssertEqual(ThreadPanelFooter(child), .readOnly)

        // Its own conversation goes to its thread; a message with the same id replaces the earlier one.
        worker.emit(.subagentMessage(.init(nativeID: "task-1", id: "prompt:0", role: .user, text: "Audit them")))
        worker.emit(.subagentMessage(.init(nativeID: "task-1", id: "m1", role: .assistant, text: "Looking")))
        worker.emit(.subagentMessage(.init(nativeID: "task-1", id: "m1", role: .assistant, text: "Looking at tests")))
        worker.emit(.subagentActivity(nativeID: "task-1", text: "npm test"))
        worker.emit(.subagent(.init(nativeID: "task-1", status: .running, title: "Audit the tests", progress: "Running npm test",
                                    startedAt: child.providerSubagent?.startedAt, stoppable: true)))
        XCTAssertEqual(model.providerSubagentProgress(try XCTUnwrap(model.panelThread(child.id)?.thread)), "Running npm test")
        model.loadThreadPanel(child.id)
        let session = try XCTUnwrap(model.threadPanelSession(child.id))
        XCTAssertEqual(session.messages.map(\.text), ["Audit them", "Looking at tests"])
        XCTAssertEqual(session.phase, .running)
        XCTAssertEqual(session.stream.activity, "npm test")
        XCTAssertEqual(model.messages, [user], "the parent's transcript keeps only its own messages")

        let project = try XCTUnwrap(model.projects.first)
        var lineage = ThreadLineage(thread: try XCTUnwrap(model.panelThread(fixture.parentID)?.thread), project: project,
                                    projects: model.projects, parentAgent: nil, subagents: [], threadStatus: { _ in .idle },
                                    taskStatus: { $0.status })
        XCTAssertEqual(lineage.active.map(\.threadID), [child.id])
        XCTAssertEqual(lineage.runningCount, 1)
        XCTAssertNotNil(lineage.active.first?.native)

        XCTAssertTrue(model.canStopProviderSubagent(child.id))
        model.stopProviderSubagent(child.id)
        XCTAssertEqual(worker.subagentStops, ["task-1"])
        XCTAssertFalse(model.canStopProviderSubagent(child.id))

        worker.emit(.subagent(.init(nativeID: "task-1", status: .cancelled, title: "Audit the tests", result: "Stopped early",
                                    startedAt: child.providerSubagent?.startedAt, completedAt: Date())))
        worker.emit(.subagentMessage(.init(nativeID: "task-1", id: "result:0", role: .assistant, text: "Stopped early")))
        XCTAssertNil(model.turnStatus(of: child.id))
        XCTAssertEqual(model.subagentsAwaited(in: fixture.parentID), 0)
        XCTAssertEqual(model.runningSubagentCount(of: fixture.parentID), 0)
        XCTAssertEqual(session.phase, .ready)
        XCTAssertEqual(session.messages.last?.text, "Stopped early")
        let settledProject = try XCTUnwrap(model.projects.first)
        lineage = ThreadLineage(thread: try XCTUnwrap(model.panelThread(fixture.parentID)?.thread), project: settledProject,
                                projects: model.projects, parentAgent: nil, subagents: [], threadStatus: { _ in .idle },
                                taskStatus: { $0.status })
        XCTAssertEqual(lineage.previous.map(\.status), [.stopped])
        XCTAssertTrue(lineage.active.isEmpty)

        // A second subagent still at work when the parent's agent goes away is interrupted.
        worker.emit(.subagent(.init(nativeID: "task-2", status: .running, prompt: nil, startedAt: Date())))
        let second = try XCTUnwrap(model.providerSubagents(of: fixture.parentID).last)
        XCTAssertEqual(second.title, String(localized: "Parent subagent 2"))
        worker.finish(prompt, reply: "Audit started.")
        XCTAssertEqual(model.backgroundSubagents(of: fixture.parentID).map(\.id), [second.id])
        XCTAssertEqual(model.runningSubagentCount(of: fixture.parentID), 1, "it still runs after the parent's turn")

        // Opening the subagent shows its conversation without starting an agent of its own. The parent's agent stays
        // while its subagent works, so leaving the parent does not interrupt it; the agent going away does.
        let workers = fixture.workers.count
        model.selectConversation(child.id, in: fixture.projectID)
        XCTAssertEqual(fixture.workers.count, workers)
        XCTAssertEqual(model.messages.map(\.text), ["Audit them", "Looking at tests", "Stopped early"])
        XCTAssertEqual(model.panelThread(second.id)?.thread.providerSubagent?.status, .running)
        XCTAssertFalse(worker.closed)
        let exit = try XCTUnwrap(worker.onClose)
        exit()
        XCTAssertEqual(model.panelThread(second.id)?.thread.providerSubagent?.status, .interrupted)
        XCTAssertEqual(model.runningSubagentCount(of: fixture.parentID), 0)

        // Both are saved with the workspace, with their state, and the first with its conversation.
        let data = try Data(contentsOf: fixture.root.appendingPathComponent(WorkspaceStore.indexName))
        let saved = try JSONDecoder().decode(Workspace.self, from: data).projects[0].conversations
            .filter { $0.providerSubagent?.parentThreadID == fixture.parentID }
        XCTAssertEqual(Set(saved.map(\.id)), [child.id, second.id])
        let savedChild = try XCTUnwrap(saved.first { $0.id == child.id }?.providerSubagent)
        XCTAssertEqual(savedChild.status, .cancelled)
        XCTAssertEqual(savedChild.result, "Stopped early")
        XCTAssertEqual(savedChild.progress, "Running npm test")
        XCTAssertEqual(savedChild.nativeID, "task-1")
        XCTAssertEqual(saved.first { $0.id == second.id }?.providerSubagent?.status, .interrupted)
        let history = WorkspaceStore.historyComponents(project: fixture.projectID, conversation: child.id)
            .reduce(fixture.root) { $0.appendingPathComponent($1, isDirectory: true) }
        XCTAssertEqual(TranscriptSnapshot.load(threadID: child.id, from: history)?.map(\.text),
                       ["Audit them", "Looking at tests", "Stopped early"])
    }

    func testASavedSubagentOpensSettledOnItsConversationAfterARestart() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let childID = UUID()
        var child = Conversation(id: childID, title: "Audit the tests", isDraft: false)
        child.providerSubagent = .init(parentThreadID: fixture.parentID, model: "claude-sonnet-5-5", nativeID: "task-1",
                                       provider: .claude, prompt: "Audit them", status: .running, startedAt: Date())
        do {
            // The store holds the workspace's lock until it goes.
            let store = try WorkspaceStore(root: fixture.root)
            var state = try store.load()
            state.projects[0].conversations.append(child)
            try store.save(state)
            let history = store.history(project: fixture.projectID, conversation: childID)
            try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
            TranscriptSnapshot.save([.init(id: "prompt:0", role: .user, text: "Audit them"),
                                     .init(id: "m1", role: .assistant, text: "Halfway")], threadID: childID, in: history)
        }

        let model = fixture.open()
        XCTAssertEqual(model.panelThread(childID)?.thread.providerSubagent?.status, .interrupted,
                       "no subagent outlives the agent that ran it")
        XCTAssertNil(model.turnStatus(of: childID))
        XCTAssertFalse(model.canStopProviderSubagent(childID))
        model.loadThreadPanel(childID)
        XCTAssertEqual(model.threadPanelSession(childID)?.messages.map(\.text), ["Audit them", "Halfway"])
        XCTAssertEqual(model.threadPanelSession(childID)?.phase, .ready)
        model.selectConversation(childID, in: fixture.projectID)
        XCTAssertTrue(fixture.workers.isEmpty, "a provider's subagent never starts an agent of its own")
        XCTAssertEqual(model.messages.map(\.text), ["Audit them", "Halfway"])
    }

    @MainActor final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("provider-subagents-\(UUID())")
        let projectID = UUID()
        let parentID = UUID()
        var workers: [DelegationWorker] = []
        var model: WorkspaceModel?

        init() throws {
            let checkout = root.appendingPathComponent("project", isDirectory: true)
            try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
            var state = Workspace()
            state.welcomeCompleted = true
            state.model = .init(provider: .openai, model: "test-parent", thinkingLevel: .high)
            state.projects = [Project(id: projectID, path: checkout.path, title: "Project", permission: .fullAccess,
                                      conversations: [Conversation(id: parentID, title: "Parent", isDraft: false)],
                                      selectedConversation: parentID)]
            state.selectedProject = projectID
            try WorkspaceStore(root: root).save(state)
        }

        func open() -> WorkspaceModel {
            let model = WorkspaceModel(root: root, keychainService: "dev.tncode.provider-subagents.fixture",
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

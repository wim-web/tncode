import XCTest
@testable import tncode

final class ConversationForkTests: XCTestCase {
    @MainActor
    func testRewindKeepsTheThreadAndRestoresThePromptWithoutSending() async throws {
        let fixture = try ForkFixture(draft: nil)
        defer { fixture.cleanUp() }
        let workspace = fixture.open()
        defer { workspace.shutdown() }
        let oldWorker = fixture.worker
        let oldEvent = oldWorker.onEvent
        let message = fixture.history[4]
        let prefix = Array(fixture.history.prefix(4))
        oldWorker.onPrepareRewind = { request in
            XCTAssertEqual(request.threadID, fixture.parentID)
            XCTAssertEqual(request.messageID, message.id)
            try fixture.stageRewind(request)
        }
        oldWorker.onCloseForRewind = {
            XCTAssertEqual(workspace.messages, fixture.history)
            XCTAssertNil(try fixture.savedWorkspace().activeProject?.conversations.first?.lastRewindID)
        }
        oldWorker.onEvent?(.contextUsage(.init(usedTokens: 10_000, maxTokens: 20_000)))

        let rewound = await workspace.rewindSentMessage(message.id, in: fixture.parentID, resend: false)
        XCTAssertTrue(rewound)
        XCTAssertTrue(oldWorker.closed)
        XCTAssertEqual(workspace.messages, prefix)
        XCTAssertEqual(workspace.draft, message.text)
        XCTAssertEqual(workspace.conversation?.id, fixture.parentID)
        XCTAssertEqual(workspace.conversation?.title, "Parent")
        XCTAssertEqual(fixture.worker.openCommand?.cwd, fixture.checkout.path)
        XCTAssertEqual(fixture.worker.openCommand?.threadID, fixture.parentID.uuidString)
        XCTAssertTrue(oldWorker.forks.isEmpty)
        let request = try XCTUnwrap(oldWorker.rewinds.first)
        let conversations = try XCTUnwrap(fixture.savedWorkspace().activeProject?.conversations)
        XCTAssertEqual(conversations.count, 1)
        let saved = try XCTUnwrap(conversations.first)
        XCTAssertEqual(saved.lastRewindID, request.requestID)
        XCTAssertEqual(saved.composerText, message.text)
        XCTAssertNil(workspace.threadContextRecords[fixture.parentID])

        oldEvent?(.history(fixture.history))
        XCTAssertEqual(workspace.messages, prefix)
        fixture.worker.onEvent?(.ready(prefix))
        XCTAssertEqual(workspace.messages, prefix)
        XCTAssertEqual(workspace.queuedMessages, [fixture.queued])
        XCTAssertTrue(workspace.queuePaused)
        XCTAssertTrue(fixture.worker.prompts.isEmpty)
    }

    @MainActor
    func testRerunOfFirstPromptRestoresItsAttachmentAndSendsOnceOnReady() async throws {
        let fixture = try ForkFixture(draft: nil)
        defer { fixture.cleanUp() }
        let workspace = fixture.open()
        defer { workspace.shutdown() }
        let worker = fixture.worker
        let payload = ComposerAttachment.Payload(mimeType: "text/plain", data: Data("Original contents".utf8))
        let file = SentAttachment(id: UUID(), name: "notes.txt", mimeType: payload.mimeType, hasImage: false, hasText: true)
        var history = fixture.history
        history[0] = ChatMessage(id: history[0].id, role: .user, text: "", attachments: [file])
        worker.sentAttachments[file.id] = payload
        worker.onEvent?(.history(history))
        worker.onPrepareRewind = { try fixture.stageRewind($0, empty: true) }

        let rewound = await workspace.rewindSentMessage(history[0].id, in: fixture.parentID, resend: true)
        XCTAssertTrue(rewound)
        let replacement = fixture.worker
        XCTAssertTrue(workspace.messages.isEmpty)
        XCTAssertTrue(worker.prompts.isEmpty)
        XCTAssertTrue(replacement.prompts.isEmpty)
        let restored = ComposerAttachment(id: file.id, name: file.name, payload: payload)
        XCTAssertEqual(workspace.composerAttachments, [restored])
        replacement.onEvent?(.ready([]))
        replacement.onEvent?(.ready([]))
        XCTAssertEqual(replacement.prompts.count, 1)
        XCTAssertEqual(replacement.prompts.first?.text, "")
        XCTAssertEqual(replacement.prompts.first?.attachments, [restored])
        XCTAssertEqual(workspace.phase, .running)
    }

    @MainActor
    func testRerunLeavesAnEditedDraftUnsent() async throws {
        let fixture = try ForkFixture(draft: nil)
        defer { fixture.cleanUp() }
        let workspace = fixture.open()
        defer { workspace.shutdown() }
        fixture.worker.onPrepareRewind = { try fixture.stageRewind($0) }

        let rewound = await workspace.rewindSentMessage(fixture.history[2].id, in: fixture.parentID, resend: true)
        XCTAssertTrue(rewound)
        workspace.draft = "Replacement draft"
        fixture.worker.onEvent?(.ready(Array(fixture.history.prefix(2))))
        XCTAssertTrue(fixture.worker.prompts.isEmpty)
        XCTAssertEqual(workspace.draft, "Replacement draft")
    }

    @MainActor
    func testExistingDraftAndSteeringAreNotEligibleForRewind() async throws {
        let fixture = try ForkFixture()
        defer { fixture.cleanUp() }
        let workspace = fixture.open()
        defer { workspace.shutdown() }
        let worker = fixture.worker
        XCTAssertTrue(workspace.sentMessageRewindBlockedByDraft)
        XCTAssertFalse(workspace.canEditSentMessages)
        let overwrote = await workspace.rewindSentMessage(fixture.history[0].id, in: fixture.parentID, resend: false)
        XCTAssertFalse(overwrote)
        XCTAssertEqual(workspace.draft, "Parent draft")

        workspace.draft = ""
        var history = fixture.history
        let steering = ChatMessage(id: UUID().uuidString, role: .user, text: "Steer the current turn")
        history.insert(steering, at: 3)
        worker.onEvent?(.history(history))
        XCTAssertFalse(workspace.editableSentMessageIDs.contains(steering.id))
        let rewoundSteer = await workspace.rewindSentMessage(steering.id, in: fixture.parentID, resend: false)
        XCTAssertFalse(rewoundSteer)
        XCTAssertTrue(worker.rewinds.isEmpty)
    }

    @MainActor
    func testMissingAttachmentLeavesTheOldWorkerAndHistoryOpen() async throws {
        let fixture = try ForkFixture(draft: nil)
        defer { fixture.cleanUp() }
        let workspace = fixture.open()
        defer { workspace.shutdown() }
        let worker = fixture.worker
        var history = fixture.history
        history[2].attachments = [.init(id: UUID(), name: "missing.txt", mimeType: "text/plain",
                                        hasImage: false, hasText: true)]
        worker.onEvent?(.history(history))

        let rewound = await workspace.rewindSentMessage(history[2].id, in: fixture.parentID, resend: false)
        XCTAssertFalse(rewound)
        XCTAssertNotNil(workspace.error)
        XCTAssertTrue(fixture.worker === worker)
        XCTAssertTrue(worker.rewinds.isEmpty)
        XCTAssertEqual(workspace.messages, history)
    }

    @MainActor
    func testChangingTheDraftWhileTheWorkerClosesAbandonsTheStagedRewind() async throws {
        let fixture = try ForkFixture(draft: nil)
        defer { fixture.cleanUp() }
        let workspace = fixture.open()
        defer { workspace.shutdown() }
        let worker = fixture.worker
        worker.onPrepareRewind = { try fixture.stageRewind($0) }
        worker.onCloseForRewind = { workspace.draft = "New draft during rewind" }

        let rewound = await workspace.rewindSentMessage(fixture.history[2].id, in: fixture.parentID, resend: true)
        XCTAssertFalse(rewound)
        let request = try XCTUnwrap(worker.rewinds.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.rewindStage(request).path))
        XCTAssertEqual(try String(contentsOf: fixture.historyFile(fixture.parentID), encoding: .utf8), "Fixture history")
        XCTAssertNil(try fixture.savedWorkspace().activeProject?.conversations.first?.lastRewindID)
        XCTAssertEqual(workspace.draft, "New draft during rewind")
        fixture.worker.onEvent?(.ready(fixture.history))
        XCTAssertEqual(workspace.messages, fixture.history)
        XCTAssertTrue(fixture.worker.prompts.isEmpty)
    }

    @MainActor
    func testForkOpensChildAndPersistsBothDirectionsWithoutSending() async throws {
        let fixture = try ForkFixture()
        defer { fixture.cleanUp() }
        let workspace = fixture.open()
        let parentWorker = fixture.worker
        let cutoff = fixture.history[3]

        workspace.resumeQueuedMessages()
        let active = try XCTUnwrap(parentWorker.prompts.last)
        parentWorker.onEvent?(.finished(turnID: active.turnID, fixture.history, error: "Fixture stopped"))
        XCTAssertEqual(workspace.queuedMessages, [fixture.queued])
        XCTAssertTrue(workspace.canForkResponse(cutoff))

        workspace.draft = "Latest parent draft"
        workspace.forkResponse(cutoff.id)
        workspace.forkResponse(cutoff.id)
        XCTAssertEqual(parentWorker.forks.count, 1)
        let command = try XCTUnwrap(parentWorker.forks.first)
        XCTAssertEqual(command.messageID, cutoff.id)
        XCTAssertFalse(workspace.canSend)
        XCTAssertFalse(workspace.canEditQueue)
        XCTAssertFalse(workspace.canOpenForkLink(fixture.parentID))
        parentWorker.onEvent?(.forked(threadID: UUID(), error: nil))
        XCTAssertEqual(workspace.conversation?.id, fixture.parentID)
        try fixture.writeHistory(command.threadID)
        parentWorker.onEvent?(.forked(threadID: command.threadID, error: nil))

        let childWorker = fixture.worker
        let inherited = Array(fixture.history.prefix(4))
        childWorker.onEvent?(.ready(inherited))
        XCTAssertEqual(workspace.conversation?.id, command.threadID)
        XCTAssertEqual(workspace.conversation?.title, "Parent fork")
        XCTAssertEqual(workspace.conversation?.forkOrigin?.threadID, fixture.parentID)
        XCTAssertEqual(childWorker.openCommand?.forkMessageID, cutoff.id)
        XCTAssertEqual(childWorker.openCommand?.cwd, fixture.checkout.path)
        XCTAssertEqual(workspace.messages.map(\.id), inherited.map(\.id))
        XCTAssertEqual(workspace.draft, "")
        XCTAssertTrue(workspace.queuedMessages.isEmpty)
        XCTAssertTrue(childWorker.prompts.isEmpty)

        workspace.openForkLink(fixture.parentID)
        fixture.worker.onEvent?(.ready(fixture.history))
        XCTAssertEqual(workspace.messages.map(\.id), fixture.history.map(\.id))
        XCTAssertEqual(workspace.draft, "Latest parent draft")
        XCTAssertEqual(workspace.queuedMessages, [fixture.queued])
        XCTAssertTrue(fixture.worker.prompts.isEmpty)
        workspace.openForkLink(command.threadID)
        fixture.worker.onEvent?(.ready(inherited))
        XCTAssertTrue(fixture.worker.prompts.isEmpty)
        workspace.shutdown()

        let saved = try fixture.savedWorkspace()
        XCTAssertEqual(saved.activeProject?.selectedConversation, command.threadID)
        XCTAssertEqual(saved.activeProject?.conversations.first { $0.id == fixture.parentID }?.composerText,
                       "Latest parent draft")
        XCTAssertEqual(saved.activeProject?.conversations.first { $0.id == fixture.parentID }?.queuedMessages,
                       [fixture.queued])
        XCTAssertEqual(saved.activeProject?.conversations.first { $0.id == command.threadID }?.forkOrigin?.messageID,
                       cutoff.id)
    }

    /// T3 Code forks from a finished run while a later one runs (canForkWhileSourceRunning): the fork opens, and the
    /// turn goes on in the background until it ends.
    @MainActor
    func testForkWhileATurnRunsOpensTheForkAndLeavesTheTurnInTheBackground() async throws {
        let fixture = try ForkFixture()
        defer { fixture.cleanUp() }
        let workspace = fixture.open()
        defer { workspace.shutdown() }
        let parentWorker = fixture.worker
        let cutoff = try XCTUnwrap(fixture.history.last)

        // A queued message being edited lives only in the open thread, so it holds the fork.
        workspace.editQueuedMessage(fixture.queued.id)
        XCTAssertFalse(workspace.canForkResponse(cutoff))
        workspace.cancelQueuedMessageEdit()

        workspace.resumeQueuedMessages()
        let active = try XCTUnwrap(parentWorker.prompts.last)
        parentWorker.onEvent?(.contextUsage(ThreadContextUsage(usedTokens: 84_213, maxTokens: 200_000)))
        XCTAssertEqual(workspace.phase, .running)
        XCTAssertTrue(workspace.canForkResponse(cutoff))
        workspace.forkResponse(cutoff.id)
        let command = try XCTUnwrap(parentWorker.forks.first)
        XCTAssertEqual(command.messageID, cutoff.id)
        XCTAssertNil(fixture.savedForkOrigin(command.threadID))
        try fixture.writeHistory(command.threadID)
        parentWorker.onEvent?(.forked(threadID: command.threadID, error: nil))

        XCTAssertEqual(workspace.conversation?.id, command.threadID)
        XCTAssertEqual(fixture.worker.openCommand?.forkMessageID, cutoff.id)
        XCTAssertEqual(fixture.savedForkOrigin(command.threadID)?.messageID, cutoff.id)
        XCTAssertNil(fixture.savedForkOrigin(command.threadID)?.sourceContext, "A running turn's reading is past the reply.")
        XCTAssertTrue(workspace.hasBackgroundTurn(fixture.parentID))
        XCTAssertEqual(workspace.turnStatus(of: fixture.parentID), .working)

        parentWorker.onEvent?(.finished(turnID: active.turnID, fixture.history + fixture.recordedTurn(fixture.queued),
                                        error: nil))
        XCTAssertFalse(workspace.hasBackgroundTurn(fixture.parentID))
        XCTAssertEqual(workspace.unseenTurnEnd(of: fixture.parentID), .done)
        XCTAssertNil(try fixture.savedWorkspace().activeProject?.conversations
            .first { $0.id == fixture.parentID }?.queuedMessages)
    }

    /// A turn that ends while its thread forks leaves what comes next to the fork: the next queued message goes out
    /// in place when the fork fails, and before the fork opens when it succeeds, running on in the background.
    @MainActor
    func testATurnThatEndsWhileItsThreadForksSendsTheNextQueuedMessageAfterTheFork() async throws {
        let fixture = try ForkFixture()
        defer { fixture.cleanUp() }
        let workspace = fixture.open()
        defer { workspace.shutdown() }
        let parentWorker = fixture.worker
        let cutoff = fixture.history[3]
        workspace.resumeQueuedMessages()
        let first = try XCTUnwrap(parentWorker.prompts.last)
        workspace.draft = "Second in parent"
        workspace.queueDraft()
        let second = try XCTUnwrap(workspace.queuedMessages.last)
        XCTAssertEqual(second.text, "Second in parent")

        workspace.forkResponse(cutoff.id)
        let refused = try XCTUnwrap(parentWorker.forks.last)
        var history = fixture.history + fixture.recordedTurn(fixture.queued)
        parentWorker.onEvent?(.finished(turnID: first.turnID, history, error: nil))
        XCTAssertEqual(parentWorker.prompts.count, 1, "The fork being written holds the next message back.")
        parentWorker.onEvent?(.forked(threadID: refused.threadID, error: "Fixture refused the fork"))
        XCTAssertEqual(workspace.conversation?.id, fixture.parentID)
        let resent = try XCTUnwrap(parentWorker.prompts.last)
        XCTAssertEqual(resent.queuedID, second.id)
        XCTAssertEqual(resent.text, second.text)
        XCTAssertEqual(workspace.phase, .running)

        workspace.draft = "Third in parent"
        workspace.queueDraft()
        let third = try XCTUnwrap(workspace.queuedMessages.last)
        workspace.forkResponse(cutoff.id)
        let command = try XCTUnwrap(parentWorker.forks.last)
        XCTAssertNotEqual(command.threadID, refused.threadID)
        history += fixture.recordedTurn(second)
        parentWorker.onEvent?(.finished(turnID: resent.turnID, history, error: nil))
        XCTAssertEqual(parentWorker.prompts.count, 2)
        try fixture.writeHistory(command.threadID)
        parentWorker.onEvent?(.forked(threadID: command.threadID, error: nil))
        XCTAssertEqual(workspace.conversation?.id, command.threadID)
        XCTAssertEqual(parentWorker.prompts.last?.queuedID, third.id)
        XCTAssertTrue(workspace.hasBackgroundTurn(fixture.parentID))
    }

    /// T3 Code's fork reads its parent's token usage from the fork point until it has its own, while it runs on the
    /// parent's provider.
    @MainActor
    func testForkReadsItsParentsContextWindowUntilItHasItsOwn() async throws {
        let fixture = try ForkFixture()
        defer { fixture.cleanUp() }
        let workspace = fixture.open()
        let parentWorker = fixture.worker
        let project = try XCTUnwrap(workspace.project)
        let parent = try XCTUnwrap(workspace.conversation)
        let provider = workspace.modelSettings(for: parent, in: project).provider
        let reading = ThreadContextUsage(usedTokens: 84_213, maxTokens: 200_000)
        parentWorker.onEvent?(.contextUsage(reading))

        let latest = try XCTUnwrap(fixture.history.last)
        workspace.forkResponse(latest.id)
        let command = try XCTUnwrap(parentWorker.forks.last)
        try fixture.writeHistory(command.threadID)
        parentWorker.onEvent?(.forked(threadID: command.threadID, error: nil))
        let childWorker = fixture.worker
        childWorker.onEvent?(.ready(fixture.history))
        let child = try XCTUnwrap(workspace.conversation)
        XCTAssertEqual(child.id, command.threadID)
        XCTAssertEqual(child.forkOrigin?.sourceContext?.provider, provider)
        XCTAssertEqual(child.forkOrigin?.sourceContext?.reading?.usage, reading)
        XCTAssertEqual(workspace.contextUsage(of: child, provider: provider), reading)
        let other: Provider = provider == .claude ? .codex : .claude
        XCTAssertNil(workspace.contextUsage(of: child, provider: other), "On another provider the parent's does not count.")
        let own = ThreadContextUsage(usedTokens: 90_000, maxTokens: 200_000)
        childWorker.onEvent?(.contextUsage(own))
        XCTAssertEqual(workspace.contextUsage(of: child, provider: provider), own)

        // A fork from an earlier reply has no reading of its parent at that point.
        workspace.forkResponse(fixture.history[3].id)
        let earlier = try XCTUnwrap(childWorker.forks.last)
        try fixture.writeHistory(earlier.threadID)
        childWorker.onEvent?(.forked(threadID: earlier.threadID, error: nil))
        fixture.worker.onEvent?(.ready(Array(fixture.history.prefix(4))))
        let grandchild = try XCTUnwrap(workspace.conversation)
        XCTAssertEqual(grandchild.id, earlier.threadID)
        XCTAssertNil(grandchild.forkOrigin?.sourceContext)
        XCTAssertNil(workspace.contextUsage(of: grandchild, provider: provider))
        workspace.shutdown()

        let saved = try fixture.savedWorkspace().activeProject?.conversations.first { $0.id == command.threadID }
        XCTAssertEqual(saved?.forkOrigin?.sourceContext?.reading?.usage, reading, "The fork keeps it across relaunches.")
    }

    @MainActor
    func testFailedPublicationAndInterruptedForkRemoveOnlyThePreparedHistory() async throws {
        let fixture = try ForkFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        let worker = fixture.worker
        let messageID = fixture.history[3].id

        model.forkResponse(messageID)
        let failed = try XCTUnwrap(worker.forks.last)
        try fixture.writeHistory(failed.threadID)
        let backup = fixture.root.appendingPathComponent("held-index")
        try FileManager.default.moveItem(at: fixture.index, to: backup)
        try FileManager.default.createDirectory(at: fixture.index, withIntermediateDirectories: false)
        worker.onEvent?(.forked(threadID: failed.threadID, error: nil))
        try FileManager.default.removeItem(at: fixture.index)
        try FileManager.default.moveItem(at: backup, to: fixture.index)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyFile(failed.threadID).path))
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.conversation?.id, fixture.parentID)
        XCTAssertEqual(try fixture.savedWorkspace().activeProject?.conversations.count, 1)

        model.forkResponse(messageID)
        let interrupted = try XCTUnwrap(worker.forks.last)
        XCTAssertNotEqual(interrupted.threadID, failed.threadID)
        try fixture.writeHistory(interrupted.threadID)
        worker.onClose?()
        XCTAssertEqual(model.phase, .closed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyFile(interrupted.threadID).path))
        XCTAssertEqual(try fixture.savedWorkspace().activeProject?.conversations.count, 1)
        XCTAssertEqual(try String(contentsOf: fixture.historyFile(fixture.parentID), encoding: .utf8), "Fixture history")
    }

    /// A fork of a thread on an agent's program starts with tncode's own history beside the file that names the
    /// agent (agent-transcript.mjs's writeFork), where a fork of a Pi thread starts with Pi's session file.
    @MainActor
    func testAgentThreadForkPublishesWithItsHistoryFilesAndAnUnfinishedOneLeavesNone() async throws {
        let fixture = try ForkFixture(model: ModelSettings(provider: .codex, model: "gpt-test"))
        defer { fixture.cleanUp() }
        // A fork the app closed before publishing leaves neither file behind.
        let abandoned = UUID()
        try fixture.leaveForkJournal(for: abandoned, publish: false)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: fixture.historyFolder(abandoned).appendingPathComponent(WorkspaceHistory.agentThreadFile).path))
        let model = fixture.open()
        defer { model.shutdown() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyFolder(abandoned).path))
        let worker = fixture.worker
        let messageID = fixture.history[3].id
        XCTAssertTrue(model.canForkResponse(fixture.history[3]))

        // The messages without the file that names their agent are not a history the fork can open.
        model.forkResponse(messageID)
        let partial = try XCTUnwrap(worker.forks.last)
        try fixture.writeAgentHistory(partial.threadID, files: [WorkspaceHistory.agentMessagesFile])
        worker.onEvent?(.forked(threadID: partial.threadID, error: nil))
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.conversation?.id, fixture.parentID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyFolder(partial.threadID).path))

        model.forkResponse(messageID)
        let command = try XCTUnwrap(worker.forks.last)
        XCTAssertEqual(command.messageID, messageID)
        try fixture.writeAgentHistory(command.threadID)
        worker.onEvent?(.forked(threadID: command.threadID, error: nil))
        XCTAssertNil(model.error)
        XCTAssertEqual(model.conversation?.id, command.threadID)
        XCTAssertEqual(model.conversation?.forkOrigin?.threadID, fixture.parentID)
        XCTAssertEqual(fixture.worker.openCommand?.threadID, command.threadID.uuidString)
        XCTAssertEqual(fixture.worker.openCommand?.forkMessageID, messageID)
        XCTAssertEqual(fixture.worker.openCommand?.config?.provider, .codex)
        for name in [WorkspaceHistory.agentMessagesFile, WorkspaceHistory.agentThreadFile] {
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: fixture.historyFolder(command.threadID).appendingPathComponent(name).path))
        }
    }

    /// An agent thread's replies offer the fork, but a side chat on it starts at no message: it gets the parent's
    /// messages as text, and the thread has no Pi session to cut.
    @MainActor
    func testSideChatOnAnAgentThreadStartsAtNoMessage() async throws {
        let fixture = try ForkFixture(model: ModelSettings(provider: .codex, model: "gpt-test"))
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        XCTAssertTrue(model.canStartSideChat)
        model.startSideChat(in: fixture.parentID)
        let scope = try XCTUnwrap(model.sideChatToOpen?.scope)
        let child = try XCTUnwrap(model.sideChat(scope))
        XCTAssertEqual(child.model.provider, .codex)
        XCTAssertNil(child.cutoff)
        XCTAssertEqual(fixture.worker.openCommand?.sideChatSource?.threadID, fixture.parentID)
        XCTAssertNil(fixture.worker.openCommand?.sideChatSource?.cutoff)
    }

    @MainActor
    func testRelaunchRollsBackUnpublishedForkAndReopensPublishedFork() async throws {
        let fixture = try ForkFixture()
        defer { fixture.cleanUp() }
        let abandoned = UUID()
        try fixture.leaveForkJournal(for: abandoned, publish: false)
        do {
            let model = fixture.open()
            XCTAssertEqual(model.conversation?.id, fixture.parentID)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.historyFile(abandoned).path))
        }

        let published = UUID()
        try fixture.leaveForkJournal(for: published, publish: true)
        let reopened = fixture.open(relaunch: true)
        XCTAssertEqual(reopened.conversation?.id, published)
        XCTAssertEqual(fixture.worker.openCommand?.threadID, published.uuidString)
        XCTAssertEqual(fixture.worker.openCommand?.forkMessageID, fixture.history[3].id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.historyFile(published).path))
        XCTAssertTrue(fixture.worker.prompts.isEmpty)

        var inherited = Array(fixture.history.prefix(4))
        inherited[3].canFork = false
        inherited[3].incompleteReply = .interrupted
        fixture.worker.onEvent?(.ready(inherited))
        let origin = try XCTUnwrap(reopened.conversation?.forkOrigin)
        XCTAssertEqual(origin.messageID, inherited[3].id)
        reopened.forkResponse(origin.messageID)
        XCTAssertTrue(fixture.worker.forks.isEmpty)
        reopened.openForkLink(origin.threadID)
        fixture.worker.onEvent?(.ready(inherited + fixture.history.suffix(2)))
        XCTAssertEqual(reopened.conversation?.id, fixture.parentID)
        reopened.openForkLink(published)
        XCTAssertEqual(fixture.worker.openCommand?.forkMessageID, origin.messageID)
    }
}

@MainActor
private final class ForkFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let parentID = UUID()
    let projectID = UUID()
    let queued = QueuedMessage(id: UUID(), text: "Waiting in parent")
    let history = (1...3).flatMap { turn in
        [ChatMessage(id: UUID().uuidString, role: .user, text: "Question \(turn)"),
         ChatMessage(id: UUID().uuidString, role: .assistant, text: "Reply \(turn)", canFork: true)]
    }
    private(set) var worker = ForkFixtureWorker()
    private let onAgent: Bool

    var checkout: URL { root.appendingPathComponent("checkout", isDirectory: true) }
    var index: URL { root.appendingPathComponent("workspace.json") }

    /// `model` puts the parent on that model, as a thread that has run on it; an agent's keeps tncode's own history.
    init(model: ModelSettings? = nil, draft: String? = "Parent draft") throws {
        onAgent = model?.provider.isAgent == true
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        let parent = Conversation(id: parentID, title: "Parent", location: .worktree(path: checkout.path, base: "main"),
                                  isDraft: false, composerText: draft, queuedMessages: [queued],
                                  modelSelection: model, historyModel: model)
        let project = Project(id: projectID, path: root.path, title: "Project",
                              conversations: [parent], selectedConversation: parentID, createdAt: Date())
        try WorkspaceStore(root: root).save(Workspace(projects: [project], selectedProject: projectID))
        try FileManager.default.createDirectory(at: historyFile(parentID).deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try writeThreadHistory(parentID)
    }

    func open(relaunch: Bool = false) -> WorkspaceModel {
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.fork.fixture",
                                   readCredential: { _ in "test-key" }, makeProcess: { _, _ in
            self.worker = ForkFixtureWorker()
            return self.worker
        }, makeAgentProcess: { _, _ in
            self.worker = ForkFixtureWorker()
            return self.worker
        })
        if relaunch { model.start() }
        else {
            model.connect()
            worker.onEvent?(.ready(history))
        }
        return model
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    func savedWorkspace() throws -> Workspace {
        try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: index))
    }

    func savedForkOrigin(_ id: UUID) -> Conversation.ForkOrigin? {
        (try? savedWorkspace())?.activeProject?.conversations.first { $0.id == id }?.forkOrigin
    }

    /// The messages a turn that sent the queued `item` records.
    func recordedTurn(_ item: QueuedMessage) -> [ChatMessage] {
        [ChatMessage(id: UUID().uuidString, role: .user, text: item.text, queuedID: item.id),
         ChatMessage(id: UUID().uuidString, role: .assistant, text: "Reply to \(item.text)", canFork: true)]
    }

    func historyFile(_ id: UUID) -> URL {
        WorkspaceStore.historyComponents(project: projectID, conversation: id).reduce(root) {
            $0.appendingPathComponent($1, isDirectory: true)
        }.appendingPathComponent(id.uuidString + ".jsonl")
    }

    func historyFolder(_ id: UUID) -> URL { historyFile(id).deletingLastPathComponent() }

    func rewindStage(_ request: PrepareRewind) -> URL {
        historyFolder(parentID).appendingPathComponent(".rewind-" + request.requestID.uuidString, isDirectory: true)
    }

    func stageRewind(_ request: PrepareRewind, empty: Bool = false) throws {
        let directory = rewindStage(request)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        if !empty {
            try Data("Fixture prefix".utf8).write(to: directory.appendingPathComponent(historyFile(parentID).lastPathComponent))
        }
    }

    func writeHistory(_ id: UUID) throws {
        try Data("Fixture history".utf8).write(to: historyFile(id))
    }

    /// The history of a thread on the parent's model.
    func writeThreadHistory(_ id: UUID) throws {
        if onAgent { try writeAgentHistory(id) } else { try writeHistory(id) }
    }

    /// What agent-transcript.mjs's writeFork leaves in a fork's folder.
    func writeAgentHistory(_ id: UUID,
                           files: [String] = [WorkspaceHistory.agentMessagesFile, WorkspaceHistory.agentThreadFile]) throws {
        for name in files { try Data("Fixture history".utf8).write(to: historyFolder(id).appendingPathComponent(name)) }
    }

    func leaveForkJournal(for id: UUID, publish: Bool) throws {
        let store = try WorkspaceStore(root: root)
        var workspace = try store.load()
        try store.prepareHistory(.init(projectID: projectID, threadID: id), in: workspace)
        try writeThreadHistory(id)
        if publish {
            workspace.projects[0].conversations.append(Conversation(
                id: id, title: "Parent fork", isDraft: false,
                forkOrigin: .init(threadID: parentID, messageID: history[3].id)
            ))
            workspace.projects[0].selectedConversation = id
            try store.save(workspace)
        }
    }
}

@MainActor
private final class ForkFixtureWorker: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private(set) var openCommand: OpenConversation?
    private(set) var forks: [ForkConversation] = []
    private(set) var prompts: [SendPrompt] = []
    private(set) var rewinds: [PrepareRewind] = []
    private(set) var closed = false
    var sentAttachments: [UUID: ComposerAttachment.Payload] = [:]
    var onPrepareRewind: ((PrepareRewind) throws -> Void)?
    var onCloseForRewind: (() throws -> Void)?

    func send(_ command: any Encodable) throws {
        if let command = command as? OpenConversation { openCommand = command }
        if let command = command as? ForkConversation { forks.append(command) }
        if let command = command as? SendPrompt { prompts.append(command) }
        if let command = command as? ReadSentAttachment {
            onEvent?(.sentAttachment(requestID: command.requestID, sentAttachments[command.attachmentID]))
        }
        if let command = command as? PrepareRewind {
            rewinds.append(command)
            try onPrepareRewind?(command)
            onEvent?(.rewindPrepared(requestID: command.requestID, error: nil))
        }
    }

    func closeForRewind() async {
        XCTAssertNoThrow(try onCloseForRewind?())
        close()
    }

    func close() {
        closed = true
        onEvent = nil
        onClose = nil
    }
}

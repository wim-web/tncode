import XCTest
@testable import tncode

final class QueuedMessageTests: XCTestCase {
    @MainActor
    func testEditingAPausedQueueWithoutAKeyPreservesTheDraftAndChecksAtDelivery() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let note = try ComposerAttachment(name: "queue.txt", payload: ComposerAttachment.payload(for: Data("queued note".utf8)))
        let item = QueuedMessage(text: "Before editing", attachments: [note])
        do {
            let store = try WorkspaceStore(root: fixture.root)
            var saved = try store.load()
            saved.projects[0].conversations[0].composerText = "Ordinary draft"
            saved.projects[0].conversations[0].queuedMessages = [item]
            try store.save(saved)
        }
        var credential: String?
        let worker = QueueWorker()
        let model = WorkspaceModel(root: fixture.root, keychainService: UUID().uuidString,
                                   credentialExists: { _ in credential != nil }, readCredential: { _ in credential },
                                   makeProcess: { _, _ in worker })
        defer { model.shutdown() }
        model.connect()
        worker.emit(.ready([]))
        model.editQueuedMessage(item.id)
        model.draft = "Updated follow-up"
        credential = "queued note"
        model.updateQueuedMessage()
        XCTAssertEqual(model.editingQueuedMessageID, item.id)
        XCTAssertEqual(model.queuedMessages, [item])
        XCTAssertTrue(model.error?.contains("attachment") == true)
        credential = nil
        model.updateQueuedMessage()
        XCTAssertNil(model.settingsRequest)
        XCTAssertNil(model.editingQueuedMessageID)
        XCTAssertEqual(model.draft, "Ordinary draft")
        let expected = QueuedMessage(id: item.id, text: "Updated follow-up", attachments: [note])
        XCTAssertEqual(model.queuedMessages, [expected])
        let index = fixture.root.appendingPathComponent("workspace.json")
        let saved = try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: index))
        XCTAssertEqual(saved.activeProject?.conversations.first?.queuedMessages, [expected])
        XCTAssertTrue(worker.prompts.isEmpty)
        model.resumeQueuedMessages()
        XCTAssertEqual(model.settingsRequest?.destination.anchor, .apiKey)
        XCTAssertEqual(model.queuedMessages, [expected])
        XCTAssertTrue(worker.prompts.isEmpty)
    }

    @MainActor
    func testEachPromptCarriesItsProjectsResponseStreaming() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        let worker = fixture.worker
        var modes: [ResponseStreamingMode?] = []
        func turn(_ text: String) throws {
            let prompt = try worker.start(text, in: model)
            modes.append(prompt.responseStreaming)
            worker.finish(prompt)
        }
        try turn("Default")
        try model.updateResponseStreamingMode(.turn)
        try turn("All projects")
        try model.updateResponseStreamingMode(.paragraph, forProject: fixture.project)
        try turn("Project override")
        try model.updateResponseStreamingMode(nil, forProject: fixture.project)
        try turn("Follows All projects")
        XCTAssertEqual(modes, [.paragraph, .turn, .paragraph, .turn])

        let index = fixture.root.appendingPathComponent("workspace.json")
        let saved = try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: index))
        XCTAssertEqual(saved.responseStreamingMode, .turn)
        XCTAssertNil(saved.projects.first?.responseStreamingMode)
        try model.updateResponseStreamingMode(.paragraph)
        XCTAssertNil(model.workspace.responseStreamingMode, "The default is stored as no setting.")
    }

    @MainActor
    func testSettingsLinksPreserveTheActiveTurnAndItsQueue() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        let worker = fixture.worker
        let active = try worker.start("Active", in: model)
        fixture.append(["First", "Second"], in: model)
        let items = model.queuedMessages
        model.draft = "Unsent follow-up"
        let index = fixture.root.appendingPathComponent("workspace.json")
        let saved = try Data(contentsOf: index)

        let project = try XCTUnwrap(model.project)
        let links = [
            "tncode://settings", "tncode://settings/appearance", "tncode://settings/chat",
            "tncode://usage", "tncode://projects/\(project.id)",
            "tncode://settings/open-source-licenses", "tncode://settings/about#app-version",
            "tncode://projects/\(UUID())", "tncode://settings/general?machine=elsewhere",
        ]
        for text in links {
            let url = try XCTUnwrap(URL(string: text))
            XCTAssertTrue(model.openSettingsLink(url))
            XCTAssertEqual(model.conversation?.id, fixture.thread)
            XCTAssertEqual(model.phase, .running)
            XCTAssertEqual(model.queuedMessages, items)
            XCTAssertEqual(model.draft, "Unsent follow-up")
            XCTAssertEqual(try Data(contentsOf: index), saved)
            XCTAssertEqual(worker.prompts.map(\.turnID), [active.turnID])
        }
        worker.finish(active)
        XCTAssertEqual(worker.prompts.last?.queuedID, items[0].id)
    }

    @MainActor
    func testQueueEditsPreserveDraftAndDrainInOrderAfterTheActiveTurn() async throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        let worker = fixture.worker
        let active = try worker.start("Active", in: model)
        fixture.append(["First", "Second", "Remove", "Fourth"], in: model)
        let items = model.queuedMessages
        XCTAssertEqual(items.count, 4)
        XCTAssertEqual(worker.prompts.count, 1)

        model.draft = "My unfinished draft"
        model.editQueuedMessage(items[1].id)
        model.draft = "Discard this edit"
        model.cancelQueuedMessageEdit()
        XCTAssertEqual(model.draft, "My unfinished draft")
        XCTAssertEqual(model.queuedMessages, items)
        model.editQueuedMessage(items[1].id)
        model.draft = "Edited"
        model.updateQueuedMessage()
        XCTAssertEqual(model.draft, "My unfinished draft")
        XCTAssertEqual(model.queuedMessages.map(\.id), items.map(\.id))
        model.removeQueuedMessage(items[2].id)
        model.moveQueuedMessageToFront(items[3].id)
        XCTAssertEqual(model.queuedMessages.map(\.text), ["Fourth", "First", "Edited"])

        worker.finish(active)
        let fourth = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(fourth.queuedID, items[3].id)
        XCTAssertNotEqual(fourth.turnID, active.turnID)
        worker.finish(fourth)
        let first = try XCTUnwrap(worker.prompts.last)
        worker.finish(first)
        let edited = try XCTUnwrap(worker.prompts.last)
        worker.finish(edited)
        XCTAssertEqual(worker.prompts.map(\.text), ["Active", "Fourth", "First", "Edited"])
        XCTAssertEqual(model.draft, "My unfinished draft")
        XCTAssertNil(model.conversation?.queuedMessages)
        XCTAssertEqual(model.phase, .ready)
    }

    @MainActor
    func testTypingAQueueEditTellsTheViewsOnlyWhenItsButtonChanges() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        let active = try fixture.worker.start("Active", in: model)
        fixture.append(["First"], in: model)
        let item = try XCTUnwrap(model.queuedMessages.first)
        model.draft = "Unfinished draft"
        model.editQueuedMessage(item.id)
        var announced = 0
        let observation = model.objectWillChange.sink { announced += 1 }
        defer { observation.cancel() }

        model.draft = ""
        XCTAssertEqual(announced, 1)
        XCTAssertFalse(model.canUpdateQueuedMessage)
        for character in "Edited text" { model.draft += String(character) }
        XCTAssertEqual(announced, 2)
        XCTAssertTrue(model.canUpdateQueuedMessage)
        XCTAssertEqual(model.draft, "Edited text")
        model.updateQueuedMessage()
        XCTAssertNil(model.editingQueuedMessageID)
        XCTAssertEqual(model.queuedMessages.map(\.text), ["Edited text"])
        XCTAssertEqual(model.draft, "Unfinished draft")
        fixture.worker.finish(active)
        XCTAssertEqual(fixture.worker.prompts.map(\.text), ["Active", "Edited text"])
    }

    @MainActor
    func testPromotingAnItemUsesTheActiveTurnAndStopPausesTheRest() async throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        let worker = fixture.worker
        let active = try worker.start("Active", in: model)
        fixture.append(["Keep", "Promote", "Start this one"], in: model)
        let items = model.queuedMessages
        worker.emit(.inputMode(turnID: active.turnID, .steer))

        model.draft = "Direct steer"
        model.queueDraft(steering: true)
        model.sendQueuedMessageNow(items[1].id)
        XCTAssertEqual(worker.queuedInputs.map(\.text), ["Direct steer", "Promote"])
        XCTAssertEqual(worker.queuedInputs.map(\.turnID), [active.turnID, active.turnID])
        XCTAssertEqual(worker.queuedInputs.last?.queuedID, items[1].id)
        XCTAssertEqual(model.queuedMessages.map(\.id), [items[0].id, items[2].id])
        model.cancel()
        XCTAssertEqual(worker.commands.compactMap { $0 as? CancelPrompt }.last?.turnID, active.turnID)
        worker.finish(active)
        XCTAssertTrue(model.queuePaused)
        XCTAssertEqual(model.queuedMessages, items + [QueuedMessage(id: worker.queuedInputs[0].queuedID, text: "Direct steer")])

        model.sendQueuedMessageNow(items[2].id)
        let picked = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(picked.queuedID, items[2].id)
        worker.finish(picked, recorded: false, error: "Fixture could not start the model.")
        XCTAssertTrue(model.queuePaused)
        XCTAssertEqual(worker.prompts.count, 2)
        XCTAssertEqual(model.queuedMessages.first(where: { $0.id == picked.queuedID })?.text, picked.text)
        model.resumeQueuedMessages()
        XCTAssertEqual(worker.prompts.last?.queuedID, items[0].id)
    }

    @MainActor
    func testLateFinishAndOldStopDeadlinesStayWithTheirTurn() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let oldWorker = fixture.worker
        let originalThread = try XCTUnwrap(model.conversation?.id)
        let oldEvent = try XCTUnwrap(oldWorker.onEvent)
        let first = try oldWorker.start("First", in: model)
        model.cancel()
        oldWorker.finish(first)
        XCTAssertEqual(model.phase, .ready)
        model.selectConversation(fixture.other, in: fixture.project)
        let worker = fixture.worker
        worker.emit(.ready([]))
        let second = try worker.start("Second", in: model)
        model.cancel()
        worker.finish(second)
        let third = try worker.start("Third", in: model)
        fixture.append(["Wait for resume"], in: model)
        model.cancel()

        oldEvent(.finished(turnID: third.turnID, [], error: "Old helper"))
        worker.finish(second)
        model.stopAcknowledgementExpired(turnID: first.turnID, threadID: originalThread, from: oldWorker)
        model.stopAcknowledgementExpired(turnID: second.turnID, threadID: fixture.other, from: worker)
        XCTAssertEqual(model.phase, .stopping)
        XCTAssertNil(model.error)
        model.stopAcknowledgementExpired(turnID: third.turnID, threadID: fixture.other, from: worker)
        XCTAssertEqual(model.phase, .stopTimedOut)
        worker.finish(third)
        model.cancel()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertTrue(model.queuePaused)
        XCTAssertEqual(model.queuedMessages.map(\.text), ["Wait for resume"])
        XCTAssertEqual(worker.prompts.map(\.text), ["Second", "Third"])
        XCTAssertEqual(worker.commands.compactMap { ($0 as? CancelPrompt)?.turnID }, [second.turnID, third.turnID])
    }

    @MainActor
    func testRestartReconcilesRecordedIDsAndKeepsUnconfirmedMessagesInTheirThread() async throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        var model: WorkspaceModel? = fixture.open()
        let oldWorker = fixture.worker
        let active = try oldWorker.start("Active", in: XCTUnwrap(model))
        fixture.append(["Same text", "Same text", "Worker never recorded this"], in: try XCTUnwrap(model))
        let ids = try XCTUnwrap(model).queuedMessages.map(\.id)
        oldWorker.finish(active)
        let first = try XCTUnwrap(oldWorker.prompts.last)
        XCTAssertEqual(first.queuedID, ids[0])
        let saved = [ChatMessage(id: "recorded", role: .user, text: first.text, queuedID: ids[0])]
        model?.shutdown()
        model = nil

        let reopened = fixture.open(history: saved, restart: true)
        let restartedWorker = fixture.worker
        XCTAssertEqual(reopened.conversation?.id, fixture.thread)
        XCTAssertEqual(reopened.queuedMessages.map(\.id), Array(ids.dropFirst()))
        XCTAssertTrue(reopened.queuePaused)
        XCTAssertTrue(restartedWorker.prompts.isEmpty)
        reopened.selectConversation(fixture.other, in: fixture.project)
        fixture.worker.emit(.ready([]))
        XCTAssertTrue(reopened.queuedMessages.isEmpty)
        reopened.sendQueuedMessageNow(ids[1])
        XCTAssertTrue(fixture.worker.prompts.isEmpty)
        reopened.selectConversation(fixture.thread, in: fixture.project)
        fixture.worker.emit(.ready(saved))
        XCTAssertEqual(reopened.queuedMessages.map(\.id), Array(ids.dropFirst()))

        reopened.resumeQueuedMessages()
        XCTAssertEqual(fixture.worker.prompts.last?.queuedID, ids[1])
        let interruptedWorker = fixture.worker
        interruptedWorker.onClose?()
        XCTAssertEqual(reopened.phase, .closed)
        XCTAssertTrue(reopened.queuePaused)
        XCTAssertEqual(reopened.queuedMessages.map(\.id), Array(ids.dropFirst()))
        reopened.connect()
        fixture.worker.emit(.ready(saved))
        XCTAssertTrue(fixture.worker.prompts.isEmpty)
        reopened.resumeQueuedMessages()
        XCTAssertEqual(fixture.worker.prompts.last?.queuedID, ids[1])
    }

    @MainActor
    func testCompactionSkipOnlySendsChosenMessageAfterAcknowledgement() async throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        let worker = fixture.worker
        let active = try worker.start("Active", in: model)
        fixture.append(["First", "Skip with this"], in: model)
        let items = model.queuedMessages
        worker.emit(.inputMode(turnID: UUID(), .compacting))
        XCTAssertFalse(model.canSkipCompaction)
        worker.emit(.inputMode(turnID: active.turnID, .compacting))
        model.sendQueuedMessageNow(items[1].id)
        XCTAssertEqual(worker.queuedInputs.last?.type, .skipCompaction)
        XCTAssertEqual(worker.prompts.count, 1)
        worker.emit(.compactionSkipped(turnID: active.turnID, queuedID: items[1].id))
        worker.finish(active)
        XCTAssertEqual(worker.prompts.last?.queuedID, items[1].id)
        XCTAssertEqual(worker.prompts.last?.skipCompaction, true)
        XCTAssertEqual(model.queuedMessages, [items[0]])
    }

    @MainActor
    func testUnrecordedFirstTurnLeavesTheDraftFreeToInheritANewAccount() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        model.startScratchThread()
        let worker = fixture.worker
        worker.emit(.ready([]))
        let id = try XCTUnwrap(model.conversation?.id)
        let original = model.effectiveModel
        model.draft = "Keep my first prompt"
        model.send()
        let attempt = try XCTUnwrap(worker.prompts.first)
        XCTAssertEqual(model.conversation?.historyModel, original)
        worker.finish(attempt, recorded: false, error: "Rejected before recording")
        XCTAssertNil(model.conversation?.historyModel)
        XCTAssertEqual(model.draft, "Keep my first prompt")
        var replacement = original
        replacement.endpoint += "/another-endpoint"
        try model.applySettings(replacement, in: .workspace, newKey: "", removeKey: false)
        XCTAssertEqual(model.effectiveModel, replacement)
        XCTAssertEqual(model.conversation?.id, id)
        XCTAssertEqual(worker.prompts.count, 1)
    }

    @MainActor
    func testUnrecordedFirstTurnInheritsDefaultChangedBeforeRejection() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        model.startScratchThread()
        let worker = fixture.worker
        worker.emit(.ready([]))
        model.draft = "Retry this prompt"
        model.send()
        let attempt = try XCTUnwrap(worker.prompts.first)
        var replacement = model.effectiveModel
        replacement.model = "new-default"
        try model.applySettings(replacement, in: .workspace, newKey: "", removeKey: false)
        worker.finish(attempt, recorded: false, error: "Rejected before recording")

        XCTAssertEqual(model.draft, "Retry this prompt")
        XCTAssertEqual(model.effectiveModel, replacement)
    }

    @MainActor
    func testSubmittedThreadKeepsAccountUntilAnotherIsPickedInIt() async throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        var owner: ModelSettings
        do {
            let model = fixture.open()
            let scope = try XCTUnwrap(model.draftProjectScope)
            let inherited = try XCTUnwrap(model.composerModelOptions().first)
            owner = inherited.settings
            owner.endpoint += "/other-account"
            let explicit = ComposerModelOption(settings: owner, name: "Owner", unavailableReason: nil)
            XCTAssertTrue(model.chooseComposerModel(explicit, in: scope))
            let worker = fixture.worker
            worker.emit(.ready([]))
            let active = try worker.start("Owner's history", in: model)
            fixture.append(["After Stop"], in: model)
            model.cancel()
            worker.finish(active)
            XCTAssertTrue(model.queuePaused)
            XCTAssertEqual(model.effectiveModel, owner)
            model.shutdown()
        }

        // Fail before ready, when a fresh model has not received any history.
        let reopened = WorkspaceModel(root: fixture.root, keychainService: "fixture", credentialExists: { _ in true },
                                      readCredential: { _ in fixture.key }, makeProcess: { _, _ in
            throw WorkspaceError("Fixture could not open the worker.")
        })
        reopened.connect()
        XCTAssertEqual(reopened.phase, .closed)
        XCTAssertTrue(reopened.messages.isEmpty)
        let scope = try XCTUnwrap(reopened.draftProjectScope)
        // The thread stays on the account its history belongs to, whatever new threads would start on.
        XCTAssertEqual(reopened.effectiveModel, owner)
        XCTAssertEqual(reopened.conversation?.modelSelection, owner)
        XCTAssertEqual(reopened.queuedMessages.map(\.text), ["After Stop"])
        // T3 Code's provider switch: another account is offered, and picking it in the thread moves the thread.
        let inherited = try XCTUnwrap(reopened.composerModelOptions().first { $0.settings.account != owner.account })
        XCTAssertNil(inherited.unavailableReason)
        XCTAssertTrue(reopened.chooseComposerModel(inherited, in: scope))
        XCTAssertEqual(reopened.effectiveModel, inherited.settings)
        XCTAssertTrue(reopened.chooseComposerModel(.init(settings: owner, name: "Owner", unavailableReason: nil), in: scope))

        var sameAccount = owner
        sameAccount.model = "replacement-model"
        let replacement = ComposerModelOption(settings: sameAccount, name: sameAccount.model, unavailableReason: nil)
        XCTAssertTrue(reopened.chooseComposerModel(replacement, in: scope))
        XCTAssertEqual(reopened.conversation?.modelSelection, sameAccount)
    }

    @MainActor
    func testCompactionReopensChosenModelAndKeepsSelectedRowAcrossFailure() async throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let first = fixture.worker
        let active = try first.start("Active", in: model)
        fixture.append(["Wait", "Selected"], in: model)
        let items = model.queuedMessages
        var next = model.effectiveModel
        next.model = "next-model"
        let choice = ComposerModelOption(settings: next, name: next.model, unavailableReason: nil)
        XCTAssertTrue(model.chooseComposerModel(choice, in: try XCTUnwrap(model.draftProjectScope)))
        first.emit(.inputMode(turnID: active.turnID, .compacting))
        model.sendQueuedMessageNow(items[1].id)
        first.emit(.compactionSkipped(turnID: active.turnID, queuedID: items[1].id))
        first.finish(active)
        XCTAssertEqual(first.prompts.map(\.text), ["Active"])
        XCTAssertEqual(model.phase, .connecting)
        fixture.worker.onClose?()
        XCTAssertTrue(model.queuePaused)
        XCTAssertEqual(model.queuedMessages.map(\.id), items.map(\.id))
        model.connect()
        let reopened = fixture.worker
        XCTAssertEqual(reopened.commands.compactMap { $0 as? OpenConversation }.first?.config, next)
        reopened.emit(.ready(model.messages))
        XCTAssertTrue(reopened.prompts.isEmpty)
        model.sendQueuedMessageNow(items[1].id)
        let selected = try XCTUnwrap(reopened.prompts.first)
        XCTAssertEqual(selected.queuedID, items[1].id)
        XCTAssertEqual(selected.skipCompaction, true)
        model.cancel()
        reopened.finish(selected)
        XCTAssertTrue(model.queuePaused)
        XCTAssertEqual(reopened.prompts.count, 1)
        XCTAssertEqual(model.queuedMessages.map(\.id), [items[0].id])
        XCTAssertEqual(model.messages.filter { $0.queuedID == items[1].id }.count, 1)
    }

    @MainActor
    func testStopAfterSkipAcknowledgementKeepsQueuePausedOnNewModel() async throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let worker = fixture.worker
        let first = try worker.start("Active", in: model)
        fixture.append(["First", "Selected"], in: model)
        let ids = model.queuedMessages.map(\.id)
        let selected = try XCTUnwrap(ids.last)
        var b = model.effectiveModel
        b.model = "model-b"
        XCTAssertTrue(model.chooseComposerModel(.init(settings: b, name: b.model, unavailableReason: nil),
                                                in: try XCTUnwrap(model.draftProjectScope)))
        worker.emit(.inputMode(turnID: first.turnID, .compacting))
        model.sendQueuedMessageNow(selected)
        worker.emit(.compactionSkipped(turnID: first.turnID, queuedID: selected))
        model.cancel()
        worker.finish(first)
        XCTAssertEqual(model.phase, .connecting)
        fixture.worker.emit(.ready(model.messages))
        XCTAssertTrue(model.queuePaused)
        XCTAssertEqual(model.queuedMessages.map(\.id), ids)
        XCTAssertEqual(worker.prompts.count, 1)
        XCTAssertTrue(fixture.worker.prompts.isEmpty)
    }

    @MainActor
    func testRejectedSteerAndCredentialTextStayOutOfTheModel() async throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        let worker = fixture.worker
        let active = try worker.start("Active", in: model)
        fixture.append([fixture.key, "Steer this"], in: model)
        let item = try XCTUnwrap(model.queuedMessages.first)
        XCTAssertEqual(model.queuedMessages.count, 1)
        model.editQueuedMessage(item.id)
        model.draft = "Do not save \(fixture.key)"
        model.updateQueuedMessage()
        XCTAssertEqual(model.queuedMessages, [item])
        model.cancelQueuedMessageEdit()
        XCTAssertFalse(try String(contentsOf: fixture.root.appendingPathComponent("workspace.json"),
                                  encoding: .utf8).contains(fixture.key))

        worker.emit(.inputMode(turnID: active.turnID, .steer))
        model.sendQueuedMessageNow(item.id)
        XCTAssertTrue(model.queuedMessages.isEmpty)
        worker.emit(.queueRejected(turnID: active.turnID, queuedID: item.id))
        worker.finish(active)
        XCTAssertTrue(model.queuePaused)
        XCTAssertEqual(model.queuedMessages, [item])
        XCTAssertEqual(worker.prompts.count, 1)
    }

    /// T3 Code switches model, effort and permissions in place; Pi restarts behind the open thread instead.
    @MainActor
    func testChoosingAModelReopensPiBehindTheOpenThread() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let first = fixture.worker
        first.finish(try first.start("Earlier turn", in: model))
        XCTAssertEqual(model.phase, .ready)
        let history = model.messages
        let revision = model.repositoryRevision
        let scope = try XCTUnwrap(model.draftProjectScope)
        func choose(_ id: String) -> ModelSettings {
            var settings = model.effectiveModel
            settings.model = id
            XCTAssertTrue(model.chooseComposerModel(.init(settings: settings, name: id, unavailableReason: nil), in: scope))
            return settings
        }

        _ = choose("next-model")
        let second = fixture.worker
        XCTAssertFalse(second === first)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertTrue(model.isReopeningForSettings)
        XCTAssertTrue(model.canChooseComposerModel)
        XCTAssertEqual(model.messages.map(\.id), history.map(\.id))
        XCTAssertEqual(model.repositoryRevision, revision)

        // A send while Pi reopens waits for it, even across another pick.
        model.draft = "Send after switching"
        XCTAssertTrue(model.canSend)
        model.send()
        XCTAssertTrue(second.prompts.isEmpty)
        XCTAssertEqual(model.draft, "Send after switching")
        let last = choose("last-model")
        let third = fixture.worker
        XCTAssertFalse(third === second)
        XCTAssertEqual(third.commands.compactMap { $0 as? OpenConversation }.first?.config, last)
        XCTAssertTrue(model.isReopeningForSettings)
        third.emit(.ready(history))
        XCTAssertFalse(model.isReopeningForSettings)
        let sent = try XCTUnwrap(third.prompts.first)
        XCTAssertEqual(third.prompts.map(\.text), ["Send after switching"])
        third.finish(sent)
        XCTAssertEqual(model.phase, .ready)

        let afterTurn = model.repositoryRevision
        let messages = model.messages.map(\.id)
        try model.updateToolPermission(.autoAcceptEdits, for: model.effectiveModel.provider,
                                       inProject: try XCTUnwrap(model.project?.id))
        XCTAssertFalse(fixture.worker === third)
        XCTAssertTrue(model.isReopeningForSettings)
        XCTAssertEqual(model.messages.map(\.id), messages)
        XCTAssertEqual(model.repositoryRevision, afterTurn)
    }

    /// The open picker keeps its rows in place when a pick changes the model in use.
    @MainActor
    func testPickingAModelKeepsThePickerOrder() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        fixture.worker.emit(.modelCatalog([.local: ["fixture": "Fixture", "beta": "Beta", "alpha": "Alpha"]]))
        func rows() -> [String] { model.composerModelProviders().flatMap { $0.options.map(\.accessibilityID) } }
        let before = rows()
        let local = try XCTUnwrap(model.composerModelProviders().first { $0.provider == .local })
        XCTAssertEqual(local.options.map(\.settings.model), ["alpha", "beta", "fixture"])
        let beta = try XCTUnwrap(local.options.first { $0.settings.model == "beta" })
        XCTAssertTrue(model.chooseComposerModel(beta, in: try XCTUnwrap(model.draftProjectScope)))
        XCTAssertEqual(model.effectiveModel.model, "beta")
        XCTAssertEqual(rows(), before)
    }

    /// T3 Code's sticky model selection: a pick in one thread is where the next new thread starts, its first send
    /// keeps it there, and a new default in Settings takes over until the next pick.
    @MainActor
    func testNewThreadsStartWithTheLastPickedModel() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let initial = model.effectiveModel
        func choose(_ id: String) throws -> ModelSettings {
            var settings = model.effectiveModel
            settings.model = id
            XCTAssertTrue(model.chooseComposerModel(.init(settings: settings, name: id, unavailableReason: nil),
                                                    in: try XCTUnwrap(model.draftProjectScope)))
            fixture.worker.emit(.ready([]))
            return settings
        }

        let picked = try choose("picked-model")
        XCTAssertEqual(model.workspace.lastPickedModel, picked)
        model.addConversation()
        fixture.worker.emit(.ready([]))
        let draft = try XCTUnwrap(model.conversation)
        XCTAssertTrue(draft.awaitsFirstSend)
        XCTAssertNil(draft.modelSelection)
        XCTAssertEqual(model.effectiveModel, picked)
        XCTAssertEqual(fixture.worker.commands.compactMap { $0 as? OpenConversation }.last?.config, try picked.validated())

        fixture.worker.finish(try fixture.worker.start("First message", in: model))
        XCTAssertEqual(model.conversation?.modelSelection, picked)

        model.selectConversation(fixture.other, in: fixture.project)
        fixture.worker.emit(.ready([]))
        let later = try choose("later-model")
        let project = try XCTUnwrap(model.project)
        let sent = try XCTUnwrap(project.conversations.first { $0.id == draft.id })
        XCTAssertEqual(model.workspace.modelSettings(for: sent, in: project), picked)
        XCTAssertEqual(model.workspace.newThreadModel(in: project), later)

        var newDefault = initial
        newDefault.model = "new-default"
        try model.applySettings(newDefault, in: .workspace, newKey: "", removeKey: false)
        XCTAssertNil(model.workspace.lastPickedModel)
        XCTAssertEqual(model.workspace.newThreadModel(in: model.project), try newDefault.validated())
    }

    @MainActor
    func testSavingDefaultModelDuringTurn() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let original = model.effectiveModel
        let background = fixture.worker
        let backgroundPrompt = try background.start("Continue in the background", in: model)
        model.selectConversation(fixture.other, in: fixture.project)
        let worker = fixture.worker
        worker.emit(.ready([]))
        let prompt = try worker.start("Keep going", in: model)
        var next = original
        next.model = "new-default"
        try model.applySettings(next, in: .workspace, newKey: "", removeKey: false)
        let data = try Data(contentsOf: fixture.root.appendingPathComponent("workspace.json"))
        let saved = try JSONDecoder().decode(Workspace.self, from: data)
        XCTAssertEqual(saved.model, next)
        XCTAssertEqual(saved.effectiveModel(), original)

        worker.emit(.partial("Still working"))
        XCTAssertEqual(model.partial, "Still working")
        let history = model.messages + [ChatMessage(id: "reply", role: .assistant, text: "Finished")]
        worker.emit(.finished(turnID: prompt.turnID, history, error: nil))
        XCTAssertEqual(model.messages.last?.text, "Finished")
        XCTAssertEqual(model.effectiveModel, original)

        model.addConversation()
        XCTAssertEqual(model.effectiveModel, next)
        XCTAssertEqual(fixture.worker.commands.compactMap { $0 as? OpenConversation }.last?.config, next)

        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertEqual(model.effectiveModel, original)
        background.finish(backgroundPrompt)
        XCTAssertEqual(model.phase, .ready)
    }

    @MainActor
    func testResettingProjectModelDuringTurn() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let inherited = model.effectiveModel
        var override = inherited
        override.model = "project-model"
        try model.applySettings(override, in: .project(fixture.project), newKey: "", removeKey: false)
        let worker = fixture.worker
        worker.emit(.ready([]))
        let prompt = try worker.start("Keep going", in: model)
        try model.resetProjectModel(fixture.project)
        worker.emit(.partial("Still working"))
        XCTAssertEqual(model.partial, "Still working")
        worker.finish(prompt)
        XCTAssertEqual(model.effectiveModel, override)

        model.addConversation()
        XCTAssertEqual(fixture.worker.commands.compactMap { $0 as? OpenConversation }.last?.config, inherited)
    }

    /// T3 Code lets you switch threads while one works; the turn keeps going and the sidebar shows it.
    @MainActor
    func testLeavingARunningThreadKeepsItsTurnGoing() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let first = fixture.worker
        let active = try first.start("Long turn", in: model)
        let started = try XCTUnwrap(model.workingSince(fixture.thread))
        XCTAssertFalse(model.blocksLeavingThread)
        model.selectConversation(fixture.other, in: fixture.project)
        XCTAssertEqual(model.conversation?.id, fixture.other)
        XCTAssertEqual(model.workingSince(fixture.thread), started)
        let second = fixture.worker
        XCTAssertFalse(second === first)
        XCTAssertFalse(first.closed)
        XCTAssertEqual(model.turnStatus(of: fixture.thread), .working)
        XCTAssertFalse(model.canChangeArchive(for: fixture.thread))
        second.emit(.ready([]))
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.turnStatus(of: fixture.other))

        // Progress and an approval request while away.
        first.emit(.partial("Halfway"))
        let approval = ToolApproval(requestID: "write-1", threadID: fixture.thread, turnID: active.turnID,
                                    tool: "write", details: "{}")
        first.emit(.toolApproval(approval))
        XCTAssertEqual(model.turnStatus(of: fixture.thread), .pendingApproval)
        XCTAssertNil(model.pendingToolApproval)

        // Coming back picks the turn up on the same worker.
        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertTrue(second.closed)
        XCTAssertTrue(fixture.worker === second)
        XCTAssertEqual(model.phase, .running)
        XCTAssertEqual(model.partial, "Halfway")
        XCTAssertEqual(model.messages.map(\.text), ["Long turn"])
        XCTAssertEqual(model.pendingToolApproval?.requestID, "write-1")
        XCTAssertTrue(model.backgroundTurns.isEmpty)
        XCTAssertEqual(model.turnStatus(of: fixture.thread), .pendingApproval)
        model.respond(to: "write-1", with: .approve)
        XCTAssertEqual(first.commands.compactMap { $0 as? ToolApprovalResult }.map(\.requestID), ["write-1"])
        first.finish(active)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNil(model.turnStatus(of: fixture.thread))
        XCTAssertNil(model.workingSince(fixture.thread))
        // It ended while open, so the sidebar has nothing unread to show.
        XCTAssertNil(model.unseenTurnEnd(of: fixture.thread))
    }

    /// T3 Code sends a thread's queue wherever the user is: a turn that ends while another thread is open goes on to
    /// the next queued message, each on a worker opened for it, until the queue is empty.
    @MainActor
    func testTheQueueGoesOnWhileAnotherThreadIsOpen() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let first = fixture.worker
        let active = try first.start("Active", in: model)
        fixture.append(["First", "Second"], in: model)
        let ids = model.queuedMessages.map(\.id)
        model.selectConversation(fixture.other, in: fixture.project)
        let other = fixture.worker
        other.emit(.ready([]))
        first.finish(active)
        XCTAssertTrue(first.closed)
        let background = fixture.worker
        XCTAssertFalse(background === other)
        XCTAssertEqual(model.turnStatus(of: fixture.thread), .working)
        background.emit(.ready([]))
        XCTAssertEqual(background.prompts.map(\.text), ["First"])
        XCTAssertEqual(background.prompts.map(\.queuedID), [ids[0]])
        background.finish(try XCTUnwrap(background.prompts.first))

        let last = fixture.worker
        XCTAssertFalse(last === background)
        last.emit(.ready([]))
        XCTAssertEqual(last.prompts.map(\.text), ["Second"])
        XCTAssertEqual(last.prompts.map(\.queuedID), [ids[1]])
        last.finish(try XCTUnwrap(last.prompts.first))
        XCTAssertTrue(fixture.worker === last)
        XCTAssertNil(model.turnStatus(of: fixture.thread))
        XCTAssertEqual(model.unseenTurnEnd(of: fixture.thread), .done)
        XCTAssertEqual(model.conversation?.id, fixture.other)
        let index = fixture.root.appendingPathComponent("workspace.json")
        let saved = try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: index))
        XCTAssertNil(saved.activeProject?.conversations.first { $0.id == fixture.thread }?.queuedMessages)
    }

    /// The queue goes on in the background only where the open thread's would: a failure or Stop leaves it paused for
    /// the thread, and opening the thread while a worker opens for the queue sends from the thread itself.
    @MainActor
    func testTheBackgroundQueueWaitsWhereTheOpenThreadWouldPause() throws {
        for ending in ["failure", "stop"] {
            let fixture = try QueueFixture()
            defer { fixture.cleanUp() }
            let model = fixture.open()
            defer { model.shutdown() }
            let first = fixture.worker
            let active = try first.start("Active", in: model)
            fixture.append(["Waiting"], in: model)
            if ending == "stop" { model.cancel() }
            model.selectConversation(fixture.other, in: fixture.project)
            let other = fixture.worker
            other.emit(.ready([]))
            first.finish(active, error: ending == "failure" ? "The model request failed." : nil)
            XCTAssertTrue(fixture.worker === other, ending)
            model.selectConversation(fixture.thread, in: fixture.project)
            fixture.worker.emit(.ready([ChatMessage(id: active.turnID.uuidString, role: .user, text: "Active")]))
            XCTAssertTrue(model.queuePaused, ending)
            XCTAssertEqual(model.queuedMessages.map(\.text), ["Waiting"], ending)
            XCTAssertTrue(fixture.worker.prompts.isEmpty, ending)
        }

        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let first = fixture.worker
        let active = try first.start("Active", in: model)
        fixture.append(["Waiting"], in: model)
        let id = try XCTUnwrap(model.queuedMessages.first?.id)
        model.selectConversation(fixture.other, in: fixture.project)
        fixture.worker.emit(.ready([]))
        first.finish(active)
        let background = fixture.worker
        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertTrue(fixture.worker === background)
        XCTAssertEqual(model.phase, .connecting)
        background.emit(.ready([ChatMessage(id: active.turnID.uuidString, role: .user, text: "Active")]))
        XCTAssertEqual(background.prompts.map(\.queuedID), [id])
        XCTAssertEqual(model.phase, .running)
        XCTAssertTrue(model.queuedMessages.isEmpty)
    }

    /// A thread whose agent still runs a background command sends its queue on that agent, since a second one would
    /// open the same conversation beside it, and keeps the agent once the queue is done while the command runs.
    @MainActor
    func testTheBackgroundQueueGoesOnOnTheAgentKeptForItsBackgroundWork() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let first = fixture.worker
        let active = try first.start("Active", in: model)
        fixture.append(["First"], in: model)
        let id = try XCTUnwrap(model.queuedMessages.first?.id)
        first.emit(.backgroundTasks([AgentBackgroundTask(id: "watch", kind: .monitor, label: "Watch the build")]))
        model.selectConversation(fixture.other, in: fixture.project)
        let other = fixture.worker
        other.emit(.ready([]))
        first.finish(active)
        XCTAssertFalse(first.closed, "the monitor would end with the agent")
        XCTAssertTrue(fixture.worker === other, "a second agent would open the same conversation")
        XCTAssertEqual(first.prompts.map(\.text), ["Active", "First"])
        XCTAssertEqual(first.prompts.last?.queuedID, id)
        XCTAssertEqual(model.turnStatus(of: fixture.thread), .working)

        first.finish(try XCTUnwrap(first.prompts.last))
        XCTAssertNil(model.turnStatus(of: fixture.thread))
        XCTAssertFalse(first.closed, "the monitor still runs")
        first.emit(.backgroundTasks([]))
        XCTAssertTrue(first.closed)
    }

    /// A turn that finishes while another thread is open shows Done until its thread is opened.
    @MainActor
    func testATurnThatFinishesInTheBackgroundIsDoneUntilOpened() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let first = fixture.worker
        let active = try first.start("Background turn", in: model)
        model.selectConversation(fixture.other, in: fixture.project)
        fixture.worker.emit(.ready([]))
        XCTAssertNil(model.unseenTurnEnd(of: fixture.thread))
        first.finish(active)
        XCTAssertEqual(model.unseenTurnEnd(of: fixture.thread), .done)
        XCTAssertNil(model.workingSince(fixture.thread))
        XCTAssertNil(model.error)

        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertNil(model.unseenTurnEnd(of: fixture.thread))
    }

    /// T3 Code counts a visit only while its window is visible and focused: the open thread's turn that ends while
    /// the user is in another app shows Done until they come back.
    @MainActor
    func testTheOpenThreadIsDoneWhenItsTurnEndsOutOfSight() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let active = try fixture.worker.start("Long turn", in: model)
        model.setWorkspaceViewed(false)
        fixture.worker.finish(active)
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.unseenTurnEnd(of: fixture.thread), .done)
        XCTAssertNil(model.error)

        model.setWorkspaceViewed(true)
        XCTAssertNil(model.unseenTurnEnd(of: fixture.thread))

        // An error ends it as Failed.
        let failing = try fixture.worker.start("Failing turn", in: model)
        model.setWorkspaceViewed(false)
        fixture.worker.finish(failing, error: "The model request failed.")
        XCTAssertEqual(model.unseenTurnEnd(of: fixture.thread), .failed)
    }

    @MainActor
    func testTheOpenThreadFailsWhenItsAgentDisconnectsOutOfSight() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        _ = try fixture.worker.start("Long turn", in: model)
        model.setWorkspaceViewed(false)
        fixture.worker.emit(.fatal("The agent crashed."))
        XCTAssertEqual(model.unseenTurnEnd(of: fixture.thread), .failed)
    }

    /// Done is saved with the thread, as T3 Code keeps its last visit, so it outlasts a restart until it's opened.
    @MainActor
    func testDoneOutlastsARestartUntilTheThreadIsOpened() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        var model: WorkspaceModel? = fixture.open()
        let first = fixture.worker
        let active = try first.start("Background turn", in: XCTUnwrap(model))
        model?.selectConversation(fixture.other, in: fixture.project)
        fixture.worker.emit(.ready([]))
        first.finish(active)
        model?.shutdown()
        model = nil

        var restarted: WorkspaceModel? = fixture.open(restart: true)
        let reopened = try XCTUnwrap(restarted)
        XCTAssertNil(reopened.startupFailure.map { "\($0)" })
        XCTAssertNotEqual(reopened.conversation?.id, fixture.thread)
        XCTAssertEqual(reopened.unseenTurnEnd(of: fixture.thread), .done)
        // Opening it while the window is out of sight doesn't count as seeing it.
        reopened.setWorkspaceViewed(false)
        reopened.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertEqual(reopened.conversation?.id, fixture.thread)
        XCTAssertEqual(reopened.unseenTurnEnd(of: fixture.thread), .done)
        reopened.setWorkspaceViewed(true)
        XCTAssertNil(reopened.unseenTurnEnd(of: fixture.thread))
        reopened.shutdown()
        restarted = nil

        let again = fixture.open(restart: true)
        defer { again.shutdown() }
        XCTAssertNil(again.unseenTurnEnd(of: fixture.thread))
    }

    @MainActor
    func testATurnThatEndsInTheBackgroundReopensWithItsError() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let first = fixture.worker
        let active = try first.start("Background turn", in: model)
        model.selectConversation(fixture.other, in: fixture.project)
        fixture.worker.emit(.ready([]))
        let revision = model.repositoryRevision
        first.finish(active, error: "The model request failed.")
        XCTAssertTrue(first.closed)
        XCTAssertTrue(model.backgroundTurns.isEmpty)
        XCTAssertEqual(model.unseenTurnEnd(of: fixture.thread), .failed)
        XCTAssertEqual(model.repositoryRevision, revision + 1)
        XCTAssertNil(model.error)

        model.selectConversation(fixture.thread, in: fixture.project)
        let reopened = fixture.worker
        XCTAssertFalse(reopened === first)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertEqual(model.error, "The model request failed.")
        XCTAssertNil(model.unseenTurnEnd(of: fixture.thread))
        reopened.emit(.ready([ChatMessage(id: active.turnID.uuidString, role: .user, text: "Background turn")]))
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.messages.map(\.text), ["Background turn"])
    }

    @MainActor
    func testFailedReopenDropsTheWaitingSend() throws {
        let fixture = try QueueFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        var next = model.effectiveModel
        next.model = "next-model"
        XCTAssertTrue(model.chooseComposerModel(.init(settings: next, name: next.model, unavailableReason: nil),
                                                in: try XCTUnwrap(model.draftProjectScope)))
        model.draft = "Keep this draft"
        model.send()
        let failed = fixture.worker
        failed.onClose?()
        XCTAssertEqual(model.phase, .closed)
        XCTAssertFalse(model.isReopeningForSettings)
        XCTAssertEqual(model.draft, "Keep this draft")
        model.connect()
        fixture.worker.emit(.ready([]))
        XCTAssertTrue(fixture.worker.prompts.isEmpty)
        XCTAssertEqual(model.draft, "Keep this draft")
    }
}

@MainActor
private final class QueueFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let thread = UUID()
    let other = UUID()
    let project = UUID()
    let key = UUID().uuidString
    private(set) var worker = QueueWorker()

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("""
        {
          "projects": [{
            "id": "\(project)", "path": "\(root.path)", "title": "Fixture", "allowEdits": false,
            "selectedConversation": "\(thread)", "conversations": [
              {"id": "\(thread)", "title": "Owns queue", "archived": false},
              {"id": "\(other)", "title": "Other thread", "archived": false}
            ]
          }],
          "selectedProject": "\(project)",
          "model": {"provider": "local", "model": "fixture", "endpoint": "http://127.0.0.1:12345/v1", "contextWindow": 8192}
        }
        """.utf8).write(to: root.appendingPathComponent("workspace.json"))
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    func open(history: [ChatMessage] = [], restart: Bool = false) -> WorkspaceModel {
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.queue.fixture",
                                   credentialExists: { _ in true }, readCredential: { _ in self.key }, makeProcess: { _, _ in
            self.worker = QueueWorker()
            return self.worker
        })
        if restart { model.start() } else { model.connect() }
        worker.emit(.ready(history))
        return model
    }

    func append(_ texts: [String], in model: WorkspaceModel) {
        for text in texts {
            model.draft = text
            model.queueDraft()
        }
    }
}

@MainActor
private final class QueueWorker: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private(set) var commands: [any Encodable] = []
    private var history: [ChatMessage] = []

    var prompts: [SendPrompt] { commands.compactMap { $0 as? SendPrompt } }
    var queuedInputs: [SendQueuedInput] { commands.compactMap { $0 as? SendQueuedInput } }

    private(set) var closed = false

    func send(_ command: any Encodable) throws { commands.append(command) }
    func close() {
        closed = true
        onEvent = nil
        onClose = nil
    }
    func emit(_ event: PiEvent) { onEvent?(event) }

    func start(_ text: String, in model: WorkspaceModel) throws -> SendPrompt {
        model.draft = text
        model.send()
        let prompt = try XCTUnwrap(prompts.last)
        history.append(ChatMessage(id: prompt.turnID.uuidString, role: .user, text: text))
        emit(.history(history))
        return prompt
    }

    func finish(_ prompt: SendPrompt, recorded: Bool = true, error: String? = nil) {
        if recorded && !history.contains(where: { $0.id == prompt.turnID.uuidString }) {
            history.append(ChatMessage(id: prompt.turnID.uuidString, role: .user, text: prompt.text,
                                       queuedID: prompt.queuedID))
        }
        emit(.finished(turnID: prompt.turnID, history, error: error))
    }
}

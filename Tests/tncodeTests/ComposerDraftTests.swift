import Foundation
import XCTest
@testable import tncode

@MainActor
final class ComposerDraftTests: XCTestCase {
    func testQuitRefusesToDiscardAnUnwritableDraft() async throws {
        let fixture = try Fixture()
        let latest = "Edit made just before quitting"
        do {
            let model = fixture.open()
            try model.openProject(fixture.project)
            await wait(for: .ready, in: model)
            model.draft = "Saved text"
            XCTAssertTrue(model.savePendingComposer())
            try fixture.blockBackup()
            model.draft = latest
            XCTAssertFalse(model.terminate())
            XCTAssertEqual(model.phase, .ready)
            XCTAssertNotNil(model.composerSaveError)
            XCTAssertEqual(model.draft, latest)
            try fixture.repairBackup()
            XCTAssertTrue(model.terminate())
        }
        let reopened = fixture.open()
        reopened.start()
        XCTAssertEqual(reopened.draft, latest)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.commands.path))
        reopened.terminate()
    }

    func testFinishedSubmissionUnlocksTheDraftWhenTheBackupCannotBeSaved() async throws {
        for accepted in [false, true] {
            let fixture = try Fixture()
            let model = fixture.open()
            try model.openProject(fixture.project)
            await wait(for: .ready, in: model)
            if !accepted { try Data().write(to: fixture.reject) }
            let gate = fixture.project.appendingPathComponent("hold-response")
            try Data().write(to: gate)
            model.draft = "Send this message"
            model.send()
            XCTAssertEqual(model.phase, .running)
            try fixture.blockBackup()
            try FileManager.default.removeItem(at: gate)
            await wait(for: .ready, in: model)
            XCTAssertNotNil(model.composerSaveError)
            XCTAssertNil(model.conversation?.composerSubmission)
            XCTAssertEqual(model.draft, accepted ? "" : "Send this message")
            model.draft = "Editable follow-up"
            XCTAssertEqual(model.draft, "Editable follow-up")
            XCTAssertFalse(model.savePendingComposer())
            try fixture.repairBackup()
            XCTAssertTrue(model.savePendingComposer())
            XCTAssertNil(model.composerSaveError)
            XCTAssertEqual(try fixture.saved().activeProject?.conversations.first?.composerText, "Editable follow-up")
            XCTAssertEqual(try String(contentsOf: fixture.commands, encoding: .utf8).split(separator: "\n").count, 1)
            model.terminate()
        }
    }

    func testSwitchingAndQuittingRetainsTwoPopulatedDrafts() async throws {
        let fixture = try Fixture()
        let firstText = "  First line\nSecond line 🌱"
        let secondText = "Second conversation\n"
        let projectID: UUID
        let firstID: UUID
        let secondID: UUID

        do {
            let model = fixture.open()
            try model.openProject(fixture.project)
            projectID = try XCTUnwrap(model.project?.id)
            firstID = try XCTUnwrap(model.conversation?.id)
            model.draft = firstText
            model.addConversation()
            secondID = try XCTUnwrap(model.conversation?.id)
            XCTAssertNotEqual(firstID, secondID)
            model.draft = secondText
            model.selectConversation(firstID, in: projectID)
            model.editDraft("Late change from the other field", in: secondID)
            XCTAssertEqual(model.draft, firstText)
            model.selectConversation(secondID, in: projectID)
            XCTAssertEqual(model.draft, secondText)
            model.draft += "Edited immediately before quit"
            model.terminate()
        }

        let reopened = fixture.open()
        defer { reopened.terminate() }
        reopened.start()
        XCTAssertEqual(reopened.conversation?.id, secondID)
        XCTAssertEqual(reopened.draft, secondText + "Edited immediately before quit")
        reopened.selectConversation(firstID, in: projectID)
        XCTAssertEqual(reopened.draft, firstText)
        XCTAssertEqual(Set(reopened.sidebarThreads.map(\.id)), [firstID, secondID])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.commands.path))
    }

    func testTypingTellsTheViewsOnlyWhenWhatTheyShowChanges() async throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { model.terminate() }
        try model.openProject(fixture.project)
        await wait(for: .ready, in: model)
        let threadID = try XCTUnwrap(model.conversation?.id)
        var announced = 0
        let observation = model.objectWillChange.sink { announced += 1 }
        defer { observation.cancel() }
        func announcements(typing text: String) throws -> Int {
            let before = announced
            try type(text, into: model)
            return announced - before
        }

        XCTAssertFalse(model.canSend)
        // Whitespace gives the draft content (it lists in the sidebar) but nothing to send.
        XCTAssertEqual(try announcements(typing: " "), 1)
        XCTAssertTrue(try XCTUnwrap(model.conversation).hasDraftContent)
        XCTAssertFalse(model.canSend)
        XCTAssertEqual(try announcements(typing: "R"), 1)
        XCTAssertTrue(model.canSend)
        XCTAssertEqual(try announcements(typing: "ename the helper"), 0)
        XCTAssertEqual(model.draft, " Rename the helper")
        XCTAssertEqual(model.conversation?.composerText, " Rename the helper")

        // `/side` turns Send into starting a side chat, which this thread can't do before its first message.
        XCTAssertTrue(model.editDraft("/sid", in: threadID))
        XCTAssertEqual(try announcements(typing: "e"), 1)
        XCTAssertFalse(model.canSend)
        XCTAssertEqual(try announcements(typing: " why"), 0)
        XCTAssertEqual(model.sideChatCommand, "why")
        let before = announced
        XCTAssertTrue(model.editDraft("Rename the helper", in: threadID))
        XCTAssertEqual(announced, before + 1)
        XCTAssertTrue(model.canSend)

        // The quiet edits reach the file on the save delay, and the save tells the views nothing: they show the text
        // already, and hearing of it builds the whole window again while the next word is typed.
        let typed = announced
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(try fixture.saved().activeProject?.conversations.first { $0.id == threadID }?.composerText,
                       "Rename the helper")
        XCTAssertEqual(announced, typed)
        XCTAssertTrue(model.editDraft("", in: threadID))
        XCTAssertFalse(model.canSend)
        XCTAssertFalse(try XCTUnwrap(model.conversation).hasDraftContent)
    }

    func testATypedDraftIsSavedWhenTheThreadChangesOrTheAppQuitsBeforeTheSaveDelay() async throws {
        let fixture = try Fixture()
        let projectID: UUID
        let firstID: UUID
        let secondID: UUID
        do {
            let model = fixture.open()
            try model.openProject(fixture.project)
            projectID = try XCTUnwrap(model.project?.id)
            firstID = try XCTUnwrap(model.conversation?.id)
            try type("First draft", into: model)
            model.addConversation()
            secondID = try XCTUnwrap(model.conversation?.id)
            XCTAssertNotEqual(firstID, secondID)
            // The sidebar reads the draft it left from the workspace, and the file has it before any delay.
            let left = try XCTUnwrap(model.project?.conversations.first { $0.id == firstID })
            XCTAssertEqual(left.composerText, "First draft")
            XCTAssertTrue(model.sidebarThreads.contains { $0.id == firstID })
            XCTAssertEqual(try fixture.saved().activeProject?.conversations.first { $0.id == firstID }?.composerText,
                           "First draft")

            try type("Second draft", into: model)
            model.selectConversation(firstID, in: projectID)
            XCTAssertEqual(model.draft, "First draft")
            XCTAssertEqual(try fixture.saved().activeProject?.conversations.first { $0.id == secondID }?.composerText,
                           "Second draft")
            model.selectConversation(secondID, in: projectID)
            try type(" and a last edit", into: model)
            XCTAssertTrue(model.terminate())
        }

        let reopened = fixture.open()
        defer { reopened.terminate() }
        reopened.start()
        XCTAssertEqual(reopened.conversation?.id, secondID)
        XCTAssertEqual(reopened.draft, "Second draft and a last edit")
        reopened.selectConversation(firstID, in: projectID)
        XCTAssertEqual(reopened.draft, "First draft")
    }

    func testSendRightAfterTypingSendsEveryCharacter() async throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { model.terminate() }
        try model.openProject(fixture.project)
        await wait(for: .ready, in: model)
        try type("Send this message", into: model)
        XCTAssertTrue(model.canSend)
        model.send()
        await wait(for: .ready, in: model)
        let command = try String(contentsOf: fixture.commands, encoding: .utf8)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(command.utf8)) as? [String: String])
        XCTAssertEqual(json["text"], "Send this message")
        XCTAssertEqual(model.messages.map(\.text), ["Send this message"])
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(try fixture.saved().activeProject?.conversations.first?.composerText, nil)
    }

    func testRetargetAndDiscardPreserveTheOtherDraftAndScratchFiles() async throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { model.terminate() }
        try model.openProject(fixture.project)
        let projectID = try XCTUnwrap(model.project?.id)
        let keptID = try XCTUnwrap(model.conversation?.id)
        model.draft = "Keep this draft"

        model.startScratchThread()
        model.draft = "Move this draft"
        let scratch = try XCTUnwrap(model.project)
        let movedID = try XCTUnwrap(model.conversation?.id)
        model.switchDraftProject(to: projectID)
        XCTAssertEqual(model.conversation?.id, movedID)
        XCTAssertEqual(model.draft, "Move this draft")
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))

        model.selectConversation(keptID, in: projectID)
        model.discardDraft(movedID, in: projectID)
        XCTAssertEqual(model.conversation?.id, keptID)
        XCTAssertEqual(model.draft, "Keep this draft")
        XCTAssertFalse(try fixture.saved().activeProject?.conversations.contains { $0.id == movedID } ?? true)

        model.switchDraftProject(to: nil)
        let retainedScratch = try XCTUnwrap(model.project)
        let note = URL(fileURLWithPath: retainedScratch.path).appendingPathComponent("notes.txt")
        let fileContents = Data("Keep this file".utf8)
        try fileContents.write(to: note)
        model.discardDraft(keptID, in: retainedScratch.id)
        XCTAssertFalse(try fixture.saved().projects.contains { $0.id == retainedScratch.id })
        XCTAssertEqual(try Data(contentsOf: note), fileContents)

        model.startScratchThread()
        model.draft = "Convert this draft"
        let converted = try XCTUnwrap(model.project)
        let convertedID = try XCTUnwrap(model.conversation?.id)
        XCTAssertTrue(model.convertScratchThread(convertedID, in: converted.id))
        XCTAssertEqual(model.project?.isScratch, false)
        XCTAssertEqual(try fixture.saved().activeProject?.path, converted.path)
        XCTAssertEqual(model.conversation?.id, convertedID)
        XCTAssertEqual(model.draft, "Convert this draft")
    }

    /// Each thread without a project gets its own project, so it starts with the default permissions from
    /// Settings → Threads, both when it opens and when a draft moves out of its project.
    func testThreadsWithoutAProjectStartWithTheDefaultPermissions() throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { model.terminate() }
        try model.openProject(fixture.project)
        let projectID = try XCTUnwrap(model.project?.id)
        let draftID = try XCTUnwrap(model.conversation?.id)
        model.draft = "Move this draft"
        try model.updateDefaultToolPermission(.auto)
        XCTAssertEqual(model.project?.toolPermission, .fullAccess)

        model.startScratchThread()
        let scratch = try XCTUnwrap(model.project)
        XCTAssertTrue(scratch.isScratch)
        XCTAssertEqual(scratch.toolPermission, .auto)
        XCTAssertEqual(model.currentThreadPermission, .auto)
        XCTAssertEqual(try fixture.saved().projects.first { $0.id == scratch.id }?.toolPermission, .auto)

        model.selectConversation(draftID, in: projectID)
        XCTAssertEqual(model.draft, "Move this draft")
        try model.updateDefaultToolPermission(.supervised)
        model.switchDraftProject(to: nil)
        let moved = try XCTUnwrap(model.project)
        XCTAssertTrue(moved.isScratch)
        XCTAssertNotEqual(moved.id, scratch.id)
        XCTAssertEqual(model.conversation?.id, draftID)
        XCTAssertEqual(moved.toolPermission, .supervised)
    }

    func testDraftProjectChooserOpensSavedDraftAndMovesPopulatedDraftWithItsAttachment() throws {
        let fixture = try Fixture()
        let second = fixture.root.appendingPathComponent("Second Project", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        let firstFile = fixture.project.appendingPathComponent("notes.txt")
        let secondFile = second.appendingPathComponent("notes.txt")
        let firstBytes = Data("Contents from the first folder".utf8)
        let secondBytes = Data("Contents from the second folder".utf8)
        try firstBytes.write(to: firstFile)
        try secondBytes.write(to: secondFile)
        let model = fixture.open()
        defer { model.terminate() }

        try model.openProject(second)
        let secondID = try XCTUnwrap(model.project?.id)
        let savedDraft = try XCTUnwrap(model.conversation?.id)
        model.draft = "Saved draft in the second project"
        model.addConversation(in: secondID)
        XCTAssertNotEqual(model.conversation?.id, savedDraft)
        try model.openProject(fixture.project)
        let empty = try XCTUnwrap(model.draftProjectScope)
        model.switchDraftProject(to: secondID, from: empty)
        XCTAssertEqual(model.conversation?.id, savedDraft)
        XCTAssertEqual(model.draft, "Saved draft in the second project")
        XCTAssertEqual(model.workingDirectory, second.path)

        model.selectConversation(empty.threadID, in: empty.projectID)
        let source = try XCTUnwrap(model.draftProjectScope)
        model.draft = "Move this draft from the first project"
        XCTAssertTrue(model.attach([.file(firstFile)], to: model.attachmentTarget(for: source.threadID)))
        let attachment = try XCTUnwrap(model.composerAttachments.first)
        model.switchDraftProject(to: secondID, from: source)
        XCTAssertEqual(model.conversation?.id, source.threadID)
        XCTAssertEqual(model.draft, "Move this draft from the first project")
        XCTAssertEqual(model.workingDirectory, second.path)
        XCTAssertEqual(model.composerAttachments, [attachment])
        XCTAssertEqual(model.composerAttachments.first?.payload?.data, firstBytes)
        XCTAssertEqual(try Data(contentsOf: secondFile), secondBytes)
        XCTAssertEqual(model.project?.conversations.first { $0.id == savedDraft }?.composerText,
                       "Saved draft in the second project")
        model.switchDraftProject(to: nil, from: source)
        XCTAssertEqual(model.project?.id, secondID)

        model.switchDraftProject(to: nil, from: try XCTUnwrap(model.draftProjectScope))
        XCTAssertEqual(model.project?.title, "No project")
        XCTAssertEqual(model.conversation?.id, source.threadID)
        XCTAssertEqual(model.composerAttachments, [attachment])
        let saved = try fixture.saved()
        XCTAssertEqual(saved.activeProject?.id, model.project?.id)
        XCTAssertEqual(saved.activeProject?.selectedConversation, source.threadID)
        let matching = saved.projects.flatMap(\.conversations).filter { $0.id == source.threadID }
        XCTAssertEqual(matching.count, 1)
        XCTAssertEqual(matching.first?.composerText, "Move this draft from the first project")
        XCTAssertEqual(matching.first?.composerAttachments, [attachment])
        XCTAssertEqual(try Data(contentsOf: firstFile), firstBytes)
    }

    func testAddProjectFromDraftSelectsDestinationAndRejectsDismissedOrStaleRequests() async throws {
        let fixture = try Fixture()
        let second = fixture.root.appendingPathComponent("Second Project", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        let model = fixture.open()
        defer { model.terminate() }
        try model.openProject(fixture.project)
        model.draft = "Keep typing in this original draft"
        let source = try XCTUnwrap(model.draftProjectScope)
        model.openFolder(draftOrigin: source)
        let cancelled = try XCTUnwrap(model.projectPicker)
        model.projectPicker = nil
        do {
            try await model.openProject(.localFolder(second), request: cancelled)
            XCTFail("A dismissed chooser registered a project.")
        } catch is CancellationError {}
        XCTAssertEqual(model.draftProjectScope, source)
        XCTAssertEqual(model.draft, "Keep typing in this original draft")
        XCTAssertEqual(model.projects.count, 1)

        model.openFolder(draftOrigin: source)
        let request = try XCTUnwrap(model.projectPicker)
        try await model.openProject(.localFolder(second), request: request)
        model.projectPicker = nil
        let registered = try XCTUnwrap(model.projects.first { $0.path == second.path })
        XCTAssertEqual(model.project?.id, registered.id)
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(try fixture.saved().selectedProject, registered.id)
        model.selectConversation(source.threadID, in: source.projectID)
        XCTAssertEqual(model.draft, "Keep typing in this original draft")

        let reopened = try XCTUnwrap(model.draftProjectScope)
        model.openFolder(draftOrigin: reopened)
        let stale = try XCTUnwrap(model.projectPicker)
        model.selectProject(registered.id)
        model.selectConversation(source.threadID, in: source.projectID)
        XCTAssertNotEqual(model.draftProjectScope, reopened)
        do {
            try await model.openProject(.ghq(XCTUnwrap(GhqRemote.parse("https://github.com/fixture/stale"))), request: stale)
            XCTFail("A chooser from a previous selection cloned a repository.")
        } catch is CancellationError {}
        model.projectPicker = nil

        let created = fixture.root.appendingPathComponent("Created Project", isDirectory: true)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: false)
        model.openFolder(draftOrigin: try XCTUnwrap(model.draftProjectScope))
        try await model.openProject(.localFolder(created), request: try XCTUnwrap(model.projectPicker))
        XCTAssertEqual(model.project?.title, "Created Project")
        XCTAssertEqual(model.draft, "")
        model.projectPicker = nil
        model.openFolder(draftOrigin: try XCTUnwrap(model.draftProjectScope))
        try await model.openProject(.localFolder(fixture.project), request: try XCTUnwrap(model.projectPicker))
        XCTAssertEqual(model.project?.id, source.projectID)
        XCTAssertNotEqual(model.conversation?.id, source.threadID)
        XCTAssertEqual(model.draft, "")
        model.selectConversation(source.threadID, in: source.projectID)
        XCTAssertEqual(model.draft, "Keep typing in this original draft")
    }

    func testAddingAnExistingOrDetachedFolderOpensItsLatestThreadUnlessSettled() async throws {
        for detached in [false, true] {
            for settled in [false, true] {
                let fixture = try Fixture()
                let destination = fixture.root.appending(path: "Existing")
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                let savedDraft = Conversation(id: UUID(), title: "Unsent", isDraft: true, composerText: "Saved destination draft")
                let older = Conversation(id: UUID(), title: "Older", lastActiveAt: Date(timeIntervalSince1970: 1))
                let latest = Conversation(id: UUID(), title: "Latest", lastActiveAt: Date(timeIntervalSince1970: 2),
                                          shelf: settled ? .settled : .active)
                let archived = Conversation(id: UUID(), title: "Archived", archived: true, lastActiveAt: Date(timeIntervalSince1970: 3))
                let project = Project(id: UUID(), path: destination.path, title: "Existing", detached: detached,
                                      conversations: [savedDraft, older, latest, archived], selectedConversation: older.id)
                try WorkspaceStore(root: fixture.workspace).save(Workspace(projects: [project], welcomeCompleted: true))
                let model = fixture.open()
                defer { model.terminate() }
                try model.openProject(fixture.project)
                let source = try XCTUnwrap(model.draftProjectScope)
                model.draft = "Source draft"
                model.openFolder(draftOrigin: source)
                try await model.openProject(.localFolder(destination), request: try XCTUnwrap(model.projectPicker))
                let saved = try fixture.saved()
                XCTAssertEqual(saved.selectedProject, project.id)
                XCTAssertTrue(saved.activeProject?.detached == false)
                if settled {
                    XCTAssertEqual(model.conversation?.isDraft, true)
                    XCTAssertEqual(model.draft, "")
                    XCTAssertNotEqual(model.conversation?.id, savedDraft.id)
                } else {
                    XCTAssertEqual(model.conversation?.id, latest.id)
                }
                XCTAssertEqual(saved.activeProject?.conversations.first { $0.id == savedDraft.id }?.composerText,
                               savedDraft.composerText)
                model.selectConversation(source.threadID, in: source.projectID)
                XCTAssertEqual(model.draft, "Source draft")
            }
        }
    }

    func testListedDraftStaysInSidebarWhenClearedUntilSelectionChanges() throws {
        let fixture = try Fixture()
        let draft = Conversation(id: UUID(), title: "New thread", isDraft: true, composerText: "Saved draft")
        let other = Conversation(id: UUID(), title: "Another thread", isDraft: false)
        let project = Project(id: UUID(), path: fixture.project.path, title: "Project",
                              conversations: [draft, other], selectedConversation: draft.id)
        try WorkspaceStore(root: fixture.workspace).save(Workspace(projects: [project], selectedProject: project.id))
        let model = fixture.open()
        defer { model.terminate() }
        XCTAssertTrue(model.editDraft("", in: draft.id))
        XCTAssertEqual(model.selectedSidebarThreadID, draft.id)
        XCTAssertEqual(model.openDraftListing(for: try XCTUnwrap(model.conversation))?.title, "Saved draft")
        XCTAssertFalse(model.paletteThreads.contains { $0.id == draft.id })
        for grouped in [false, true] {
            let shelves = SidebarShelves(model: model, grouped: grouped)
            XCTAssertEqual(shelves.drafts.map(\.id), [draft.id])
        }

        model.selectConversation(other.id, in: project.id)
        XCTAssertEqual(model.conversation?.id, other.id)
        for grouped in [false, true] {
            let shelves = SidebarShelves(model: model, grouped: grouped)
            XCTAssertTrue(shelves.drafts.isEmpty)
        }
    }

    func testAddedProjectAndFirstSendAppearInTheSidebarWithoutSwitchingThreads() async throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { model.terminate() }
        try model.openProject(fixture.project)
        let project = try XCTUnwrap(model.project)
        let draft = try XCTUnwrap(model.conversation)
        func shelves(grouped: Bool) -> SidebarShelves {
            SidebarShelves(model: model, grouped: grouped)
        }

        XCTAssertEqual(shelves(grouped: false).emptyProjects.map(\.id), [project.id])
        XCTAssertEqual(shelves(grouped: true).groups.map(\.id), [project.id])
        XCTAssertTrue(shelves(grouped: false).drafts.isEmpty)

        await wait(for: .ready, in: model)
        model.draft = "Send this message"
        XCTAssertEqual(shelves(grouped: false).emptyProjects.map(\.id), [project.id])
        XCTAssertTrue(shelves(grouped: false).drafts.isEmpty)
        XCTAssertNil(model.selectedSidebarThreadID)
        XCTAssertTrue(model.paletteThreads.contains { $0.id == draft.id })
        model.send()
        XCTAssertEqual(shelves(grouped: false).drafts.map(\.id), [draft.id])
        await wait(for: .ready, in: model)

        let flat = shelves(grouped: false)
        XCTAssertEqual(flat.active.map(\.id), [draft.id])
        XCTAssertEqual(flat.active.first?.thread.title, "Send this message")
        XCTAssertTrue(flat.drafts.isEmpty)
        XCTAssertTrue(flat.emptyProjects.isEmpty)
        XCTAssertEqual(shelves(grouped: true).folderRows.map(\.id), [draft.id])
        XCTAssertEqual(model.conversation?.id, draft.id)

        try model.archiveConversation(draft.id, in: project.id, archived: true)
        XCTAssertEqual(model.conversation?.isDraft, true)
        XCTAssertTrue(shelves(grouped: false).emptyProjects.isEmpty)
        XCTAssertTrue(shelves(grouped: true).groups.isEmpty)
    }

    func testEmptyProjectPlaceholderEndsWhenLeavingOrDiscardingItsFirstDraft() throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { model.terminate() }
        func expectProjects(_ ids: [UUID], line: UInt = #line) {
            let flat = SidebarShelves(model: model, grouped: false)
            let grouped = SidebarShelves(model: model, grouped: true)
            XCTAssertEqual(flat.emptyProjects.map(\.id), ids, line: line)
            XCTAssertEqual(grouped.groups.map(\.id), ids, line: line)
        }

        try model.openProject(fixture.project)
        let first = try XCTUnwrap(model.draftProjectScope)
        expectProjects([first.projectID])
        let other = fixture.root.appending(path: "Other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try model.openProject(other)
        let second = try XCTUnwrap(model.draftProjectScope)
        expectProjects([second.projectID])

        model.draft = "Discard this draft"
        model.discardDraft(second.threadID, in: second.projectID)
        XCTAssertNotEqual(model.conversation?.id, second.threadID)
        expectProjects([])
        model.selectConversation(first.threadID, in: first.projectID)
        XCTAssertEqual(model.conversation?.id, first.threadID)
        expectProjects([])
        XCTAssertEqual(Set(model.sidebarProjectGroups.map(\.id)), [first.projectID, second.projectID])
    }

    func testSendRetainsUnrecordedTextAndClearsRecordedText() async throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { model.terminate() }
        try model.openProject(fixture.project)
        await wait(for: .ready, in: model)
        let threadID = try XCTUnwrap(model.conversation?.id)
        let projectID = try XCTUnwrap(model.project?.id)
        let text = "  Send this message  "

        model.draft = "Pasted \(Fixture.key)"
        XCTAssertTrue(model.draft.isEmpty)
        model.draft = text
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.commands.path))
        try Data().write(to: fixture.reject)
        model.send()
        await wait(for: .ready, in: model)
        XCTAssertEqual(model.draft, text)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertEqual(model.error, "The fixture declined the prompt.")

        try FileManager.default.removeItem(at: fixture.reject)
        model.send()
        model.discardDraft(threadID, in: projectID)
        await wait(for: .ready, in: model)
        XCTAssertTrue(model.draft.isEmpty)
        XCTAssertEqual(model.messages.map(\.text), ["Send this message"])
        XCTAssertEqual(model.conversation?.isDraft, false)
        model.discardDraft(threadID, in: projectID)
        XCTAssertEqual(model.conversation?.id, threadID)
        XCTAssertEqual(try fixture.saved().activeProject?.conversations.first?.composerText, nil)

        try Data().write(to: fixture.reject)
        model.draft = text
        model.send()
        await wait(for: .ready, in: model)
        XCTAssertEqual(model.draft, text)
        XCTAssertEqual(model.messages.map(\.text), ["Send this message"])

        let commands = try String(contentsOf: fixture.commands, encoding: .utf8).split(separator: "\n")
        let texts = try commands.map { line in
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String])
            return json["text"]
        }
        XCTAssertEqual(texts, Array(repeating: "Send this message", count: 3))
        for name in ["workspace.json", "workspace.previous.json"] {
            let data = try Data(contentsOf: fixture.workspace.appendingPathComponent(name))
            XCTAssertNil(data.range(of: Data(Fixture.key.utf8)))
        }
    }

    func testAnOlderDismissalCannotHideTheSameErrorAfterRetryOrSwitch() async throws {
        let fixture = try Fixture()
        let model = fixture.open()
        defer { model.terminate() }
        try model.openProject(fixture.project)
        await wait(for: .ready, in: model)
        try Data().write(to: fixture.reject)

        model.draft = "Keep this failed send"
        model.send()
        await wait(for: .ready, in: model)
        let first = try XCTUnwrap(model.errorNotice)
        model.dismissError(first)
        XCTAssertEqual(model.errorNotice?.isDismissed, true)
        XCTAssertEqual(model.draft, "Keep this failed send")
        XCTAssertTrue(model.canSend)

        model.send()
        await wait(for: .ready, in: model)
        let retry = try XCTUnwrap(model.errorNotice)
        XCTAssertEqual(retry.message, first.message)
        XCTAssertEqual(retry.threadID, first.threadID)
        model.dismissError(first)
        XCTAssertEqual(model.errorNotice?.isDismissed, false)

        model.addConversation()
        await wait(for: .ready, in: model)
        model.draft = "Another failed send"
        model.send()
        await wait(for: .ready, in: model)
        let other = try XCTUnwrap(model.errorNotice)
        XCTAssertEqual(other.message, first.message)
        XCTAssertNotEqual(other.threadID, first.threadID)
        model.dismissError(retry)
        XCTAssertEqual(model.errorNotice?.isDismissed, false)
        model.dismissError(other)
        XCTAssertEqual(model.errorNotice?.isDismissed, true)
        XCTAssertEqual(model.draft, "Another failed send")
    }

    func testMissingKeyKeepsTheDraftWithoutDispatchingIt() async throws {
        let fixture = try Fixture()
        let model = fixture.open(key: nil)
        defer { model.terminate() }
        try model.openProject(fixture.project)
        await wait(for: .ready, in: model)
        model.draft = "Keep this until a key is available"
        model.send()
        XCTAssertTrue(model.showingSettings)
        XCTAssertEqual(model.draft, "Keep this until a key is available")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.commands.path))
    }

    func testInterruptedSendChecksHistoryWithoutResubmitting() async throws {
        for recorded in [false, true] {
            let fixture = try Fixture()
            let threadID: UUID
            do {
                let model = fixture.open()
                try model.openProject(fixture.project)
                await wait(for: .ready, in: model)
                threadID = try XCTUnwrap(model.conversation?.id)
                let marker = recorded ? fixture.interruptAfterRecording : fixture.interruptBeforeRecording
                try Data().write(to: marker)
                model.draft = "Send this message"
                model.send()
                await wait(for: .closed, in: model)
                model.terminate()
            }

            let reopened = fixture.open()
            defer { reopened.terminate() }
            reopened.start()
            await wait(for: .ready, in: reopened)
            XCTAssertEqual(reopened.conversation?.id, threadID)
            XCTAssertEqual(reopened.draft, recorded ? "" : "Send this message")
            XCTAssertEqual(reopened.messages.map(\.text), recorded ? ["Send this message"] : [])
            let commands = try String(contentsOf: fixture.commands, encoding: .utf8)
            XCTAssertEqual(commands.split(separator: "\n").count, 1)
        }
    }

    func testWorktreePreparationFailureKeepsThePromptForRetry() async throws {
        let fixture = try Fixture()
        let repo = try await GitWorkspace.createRepository(named: "repository", in: fixture.root)
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", repo.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                         "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                         "commit", "--allow-empty", "-m", "Base"]
        try git.run()
        git.waitUntilExit()
        XCTAssertEqual(git.terminationStatus, 0)

        let threadID: UUID
        let projectID: UUID
        let worktrees = fixture.workspace.appendingPathComponent("worktrees")
        try Data("obstruction".utf8).write(to: worktrees)
        do {
            let model = fixture.open()
            try model.openProject(repo)
            threadID = try XCTUnwrap(model.conversation?.id)
            projectID = try XCTUnwrap(model.project?.id)
            try await model.changeThreadLocation(.create(branch: "draft-test", base: "HEAD"))
            await wait(for: .ready, in: model)
            model.draft = "Send this message"
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.commands.path))
            let failed = expectation(description: "Worktree preparation failed")
            let observation = model.$preparingWorktree.dropFirst().filter { !$0 }.first().sink { _ in failed.fulfill() }
            model.send()
            await fulfillment(of: [failed], timeout: 5)
            observation.cancel()
            XCTAssertEqual(model.conversation?.worktreeLaunch?.stage, .createCheckout)
            XCTAssertEqual(model.conversation?.worktreeLaunch?.prompt, "Send this message")
            XCTAssertTrue(model.draft.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.commands.path))
            model.discardDraft(threadID, in: projectID)
            XCTAssertEqual(model.conversation?.id, threadID)
            model.terminate()
        }

        try FileManager.default.removeItem(at: worktrees)
        let reopened = fixture.open()
        defer { reopened.terminate() }
        reopened.selectConversation(threadID, in: projectID)
        XCTAssertTrue(reopened.canRetryWorktree)
        let received = expectation(description: "Pi recorded the worktree prompt")
        let observation = reopened.$messages.filter { $0.contains { $0.role == .user } }.first().sink { _ in
            received.fulfill()
        }
        reopened.retryWorktree(threadID: threadID, launchID: reopened.conversation?.worktreeLaunch?.id)
        await fulfillment(of: [received], timeout: 5)
        observation.cancel()
        await wait(for: .ready, in: reopened)
        let path = try XCTUnwrap(reopened.workingDirectory)
        let branch = try await GitWorkspace(path: path).currentBranch()
        XCTAssertEqual(branch, "draft-test")
        XCTAssertNil(reopened.conversation?.worktreeLaunch)
        XCTAssertTrue(reopened.draft.isEmpty)
        let commands = try String(contentsOf: fixture.commands, encoding: .utf8)
        XCTAssertEqual(commands.split(separator: "\n").count, 1)
    }

    func testLegacyIndexAndArchivedComposerRemainUsable() async throws {
        let fixture = try Fixture()
        let projectID = UUID()
        let threadID = UUID()
        let projectPath = String(decoding: try JSONEncoder().encode(fixture.project.path), as: UTF8.self)
        let legacy = Data("""
            {
              "projects": [{
                "id": "\(projectID)", "path": \(projectPath), "title": "Legacy", "allowEdits": false,
                "conversations": [{"id": "\(threadID)", "title": "Old thread", "archived": false}],
                "selectedConversation": "\(threadID)"
              }],
              "selectedProject": "\(projectID)",
              "model": {"provider":"openai","model":"gpt-5-mini","endpoint":"","contextWindow":8192}
            }
            """.utf8)
        try legacy.write(to: fixture.workspace.appendingPathComponent("workspace.json"))
        do {
            let model = fixture.open()
            XCTAssertEqual(model.conversation?.id, threadID)
            XCTAssertTrue(model.draft.isEmpty)
            model.draft = "Unsent follow-up"
            try model.archiveConversation(threadID, in: projectID, archived: true)
            XCTAssertNotEqual(model.conversation?.id, threadID)
            XCTAssertFalse(model.showArchive)
            model.terminate()
        }
        let reopened = fixture.open()
        defer { reopened.terminate() }
        reopened.start()
        reopened.showArchive = true
        reopened.selectConversation(threadID, in: projectID)
        XCTAssertEqual(reopened.conversation?.archived, true)
        XCTAssertTrue(reopened.showArchive)
        XCTAssertFalse(reopened.canSend)
        reopened.discardDraft(threadID, in: projectID)
        try reopened.archiveConversation(threadID, in: projectID, archived: false)
        XCTAssertEqual(reopened.conversation?.id, threadID)
        XCTAssertEqual(reopened.draft, "Unsent follow-up")
    }

    /// Types `text` a character at a time, as the composer field reports each key.
    private func type(_ text: String, into model: WorkspaceModel) throws {
        let threadID = try XCTUnwrap(model.conversation?.id)
        for character in text {
            XCTAssertTrue(model.editDraft(model.draft + String(character), in: threadID))
        }
    }

    private func wait(for phase: WorkspaceModel.Phase, in model: WorkspaceModel) async {
        let reachedPhase = expectation(description: "Pi phase is \(phase)")
        let observation = model.$phase.filter { $0 == phase }.first().sink { _ in reachedPhase.fulfill() }
        await fulfillment(of: [reachedPhase], timeout: 5)
        observation.cancel()
    }

    private final class Fixture {
        static let key = "fixture-composer-key"
        let root: URL
        var workspace: URL { root.appendingPathComponent("workspace") }
        var project: URL { root.appendingPathComponent("project") }
        var commands: URL { project.appendingPathComponent("fixture-commands") }
        var reject: URL { project.appendingPathComponent("fixture-reject") }
        var interruptBeforeRecording: URL { project.appendingPathComponent("fixture-interrupt-before") }
        var interruptAfterRecording: URL { project.appendingPathComponent("fixture-interrupt-after") }

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            try WorkspaceStore(root: workspace).save(.init(model: ModelSettings(provider: .openai)))
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        @MainActor
        func open(key: String? = Fixture.key) -> WorkspaceModel {
            WorkspaceModel(root: workspace, keychainService: "dev.tncode.composer-tests",
                           readCredential: { _ in key }, makeProcess: { config, cwd in
                try PiProcess(config: config, cwd: cwd, executable: URL(fileURLWithPath: "/bin/sh"),
                              arguments: ["-c", Self.helper, "composer-tests", self.commands.path])
            })
        }

        func saved() throws -> Workspace {
            try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: workspace.appendingPathComponent("workspace.json")))
        }

        private var backup: URL { workspace.appendingPathComponent("workspace.previous.json") }
        private var heldBackup: URL { root.appendingPathComponent("held-index") }

        func blockBackup() throws {
            let files = FileManager.default
            if files.fileExists(atPath: backup.path) { try files.moveItem(at: backup, to: heldBackup) }
            try files.createDirectory(at: backup, withIntermediateDirectories: false)
            try Data().write(to: backup.appendingPathComponent("obstruction"))
        }

        func repairBackup() throws {
            try FileManager.default.removeItem(at: backup)
            if FileManager.default.fileExists(atPath: heldBackup.path) { try FileManager.default.moveItem(at: heldBackup, to: backup) }
        }

        private static let helper = #"""
            while IFS= read -r command; do
                case "$command" in
                    *'"type":"open"'*)
                        history=$(cat fixture-history 2>/dev/null || printf '[]')
                        printf '{"type":"ready","messages":%s}\n' "$history"
                        ;;
                    *'"type":"prompt"'*)
                        printf '%s\n' "$command" >> "$1"
                        turn=$(printf '%s' "$command" | sed -En 's/.*"turnID":"([^"]+)".*/\1/p')
                        while [ -e hold-response ]; do sleep 0.02; done
                        if [ -f fixture-interrupt-before ]; then exit 0; fi
                        if [ -f fixture-reject ]; then
                            printf '{"type":"finished","turnID":"%s","messages":%s,"error":"The fixture declined the prompt."}\n' "$turn" "$history"
                        else
                            history='[{"id":"fixture-message","role":"user","text":"Send this message"}]'
                            printf '%s' "$history" > fixture-history
                            if [ -f fixture-interrupt-after ]; then exit 0; fi
                            printf '{"type":"history","messages":%s}\n' "$history"
                            printf '{"type":"finished","turnID":"%s","messages":%s}\n' "$turn" "$history"
                        fi
                        ;;
                esac
            done
            """#
    }
}

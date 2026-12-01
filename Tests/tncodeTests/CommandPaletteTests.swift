import AppKit
import Carbon
import XCTest
@testable import tncode

@MainActor
final class CommandPaletteTests: XCTestCase {
    func testQuotedQueryRequiresTheWordsTogether() {
        let rows = [
            CommandPaletteRow(action: .settings, title: "Review build results", icon: "gearshape"),
            CommandPaletteRow(action: .home, title: "Review this build results", icon: "house")
        ]
        XCTAssertEqual(CommandPaletteRow.matching("\"review build\"", in: rows).map(\.action), [.settings])
    }

    func testActionsFollowT3OrderWordingAndShortcuts() {
        let project = Project(id: UUID(), path: "/work/Alpha", title: "Alpha")
        let thread = SidebarMessageSearch.Thread(projectID: project.id, threadID: UUID())
        let browser = UUID()
        let contents = CommandPaletteContents(projects: [project], availableProjects: [project], preferredProject: project.id,
                                              threads: [], activeThread: nil, canStartScratchThread: true,
                                              findThread: thread, findBrowserTab: browser, settingsProject: project)
        let rows = contents.commands
        XCTAssertEqual(rows.map(\.action), [
            .newThread(project.id), .chooseProject, .newScratchThread, .findInCurrentThread(thread), .findInBrowser(browser),
            .searchWorkspace(.files), .searchWorkspace(.contents), .addProject, .home, .settings, .projectSettings(project.id)
        ])
        XCTAssertEqual(rows.map(\.shortcut), ["⇧⌘N", nil, "⌥⌘N", "⌘F", "⌘F", "⌘P", "⇧⌘F", nil, nil, nil, nil])
        XCTAssertEqual(rows.first?.titleEmphasis, "Alpha")
        XCTAssertEqual(rows.first { $0.action == .settings }?.title, "Open settings")
        XCTAssertEqual(contents.results(for: ">settings", choosingProject: false).first?.action, .settings)
    }

    func testThreadAndSettingRowsCarryTheirSecondLine() {
        let active = Date(timeIntervalSince1970: 1_700_000_000)
        let conversation = Conversation(id: UUID(), title: "Investigate cache", lastActiveAt: active)
        let project = Project(id: UUID(), path: "/work/Alpha", title: "Alpha", conversations: [conversation])
        var contents = CommandPaletteContents(projects: [project], availableProjects: [project], preferredProject: nil,
                                              threads: SidebarThread.matching(in: [project], archived: false),
                                              activeThread: nil, canStartScratchThread: false)
        contents.settings = [SettingsSearchResult(page: .appearance, anchor: .colorScheme, title: "Color scheme",
                                                  keywords: "theme dark light")]
        let thread = contents.results(for: "cache", choosingProject: false).first
        XCTAssertEqual(thread?.action, .openThread(conversation.id, project: project.id))
        XCTAssertEqual(thread?.contextProject?.id, project.id)
        XCTAssertEqual(thread?.date, active)
        let setting = contents.results(for: "color scheme", choosingProject: false).first
        XCTAssertEqual(setting?.subtitle, String(localized: "Settings · \(SettingsPage.appearance.title)"))
        XCTAssertTrue(contents.results(for: "Settings", choosingProject: false).allSatisfy { $0.action != setting?.action },
                      "The subtitle is for display; it does not make every setting match \"Settings\".")
    }

    func testFailedMessageSearchSettlesUntilTheQueryChanges() {
        let conversation = Conversation(id: UUID(), title: "Unrelated")
        let project = Project(id: UUID(), path: "/work/Alpha", title: "Alpha", conversations: [conversation])
        let contents = CommandPaletteContents(projects: [project], availableProjects: [project], preferredProject: project.id,
                                              threads: SidebarThread.matching(in: [project], archived: false),
                                              activeThread: nil, canStartScratchThread: false)
        var session = CommandPaletteSession()
        session.query = "orbital lantern"
        let search = session.messageSearch(in: contents, latestMessageID: nil)
        XCTAssertNotNil(search)
        XCTAssertFalse(session.messageSearchFailed(for: search))
        session.fail(search!)
        XCTAssertTrue(session.messageSearchFailed(for: search))
        XCTAssertEqual(session.messageMatches(for: search)?.isEmpty, true)
        session.query = "orbital lanterns"
        let next = session.messageSearch(in: contents, latestMessageID: nil)
        XCTAssertFalse(session.messageSearchFailed(for: next))
        XCTAssertNil(session.messageMatches(for: next))
        session.fail(search!)
        XCTAssertFalse(session.messageSearchFailed(for: next), "A failure for an earlier query is ignored.")
    }

    func testProjectSettingsUsesTheActiveFolderEvenWhenTheSidebarFiltersItOut() {
        let other = Project(id: UUID(), path: "/first/Project", title: "Project")
        let active = Project(id: UUID(), path: "/second/Project", title: "Project")
        let contents = CommandPaletteContents(projects: [other], availableProjects: [other], preferredProject: active.id,
                                              threads: [], activeThread: nil, canStartScratchThread: true,
                                              settingsProject: active)
        XCTAssertEqual(contents.results(for: ">Project settings", choosingProject: false).map(\.action),
                       [.projectSettings(active.id)])
    }

    func testProjectChoicesKeepNumbersAndPositionsWhileSearchingAndPinning() throws {
        var projects = (1...10).map { Project(id: UUID(), path: "/work/Project \($0)", title: "Project \($0)") }
        projects[0].icon = .emoji("🌱")
        let preferred = projects[2]
        func contents() -> CommandPaletteContents {
            CommandPaletteContents(projects: projects, availableProjects: SidebarProjectFilter.orderedProjects(projects),
                                   preferredProject: preferred.id, threads: [], activeThread: UUID(), canStartScratchThread: true)
        }
        let original = contents().projectChoices()
        let order = original.map(\.action)
        XCTAssertEqual(Array(order.prefix(2)), [.newThread(preferred.id), .newScratchThread])
        XCTAssertEqual(original.first?.detail, [String(localized: "Current"), String(localized: "Local"), preferred.path]
            .joined(separator: " · "))
        let numbered = original.filter { $0.project != nil }
        XCTAssertEqual(numbered.compactMap(\.projectShortcut), (1...9).map(CommandPaletteSession.Key.projectNumber))
        let firstProject = try XCTUnwrap(numbered.first { $0.project?.id == projects[0].id })
        XCTAssertEqual(firstProject.project?.icon, .emoji("🌱"))
        XCTAssertEqual(firstProject.detail, String(localized: "Local") + " · " + projects[0].path)

        projects[1].pinned = true
        XCTAssertEqual(contents().projectChoices(in: order).map(\.action), order)
        let matching = contents().groups(for: preferred.path, choosingProject: true, projectOrder: order).flatMap(\.rows)
        XCTAssertEqual(matching.map(\.action), [.newThread(preferred.id)])
        var chooser = CommandPaletteSession(choosingProject: true)
        XCTAssertNil(chooser.highlighted(in: original))
        XCTAssertEqual(chooser.handle(.select, rows: original, repeated: false, composing: false), .run(.newThread(preferred.id)))
        XCTAssertEqual(chooser.handle(.down, rows: original, repeated: false, composing: false), .handled)
        XCTAssertEqual(chooser.highlighted(in: original)?.action, .newThread(preferred.id))
        XCTAssertEqual(chooser.handle(.pinProject, rows: original, repeated: false, composing: false), .toggleProjectPin(preferred.id))
        chooser.hover(.newScratchThread)
        XCTAssertEqual(chooser.handle(.pinProject, rows: original, repeated: false, composing: false), .ignored)
        XCTAssertEqual(chooser.handle(.newScratchThread, rows: original, repeated: false, composing: false), .run(.newScratchThread))
        XCTAssertEqual(chooser.handle(.projectNumber(1), rows: matching, repeated: false, composing: true), .ignored)
        XCTAssertEqual(chooser.handle(.projectNumber(1), rows: matching, repeated: false, composing: false), .run(.newThread(preferred.id)))
        XCTAssertEqual(chooser.handle(.projectNumber(2), rows: matching, repeated: false, composing: false), .handled)
    }

    func testNoProjectComesFirstWhenViewingAScratchThread() {
        let project = Project(id: UUID(), path: "/work/Project", title: "Project", pinned: true)
        let scratch = Project(id: UUID(), path: "/scratch", title: "No project", kind: .scratch)
        let contents = CommandPaletteContents(projects: [project], availableProjects: [project], preferredProject: scratch.id,
                                              threads: [], activeThread: UUID(), canStartScratchThread: true,
                                              defaultProject: project.id, activeScratchProject: scratch)
        let rows = contents.projectChoices()
        XCTAssertEqual(rows.map(\.action), [.newScratchThread, .newThread(project.id)])
        XCTAssertEqual(rows.map(\.projectShortcut), [.newScratchThread, .projectNumber(1)])
    }

    func testPinnedScratchKeepsItsGroupPositionUnderThePreferredProject() {
        let current = Project(id: UUID(), path: "/current", title: "Current")
        let pinned = Project(id: UUID(), path: "/pinned", title: "Pinned", pinned: true)
        let scratch = Project(id: UUID(), path: "/scratch", title: "No project", pinned: true, kind: .scratch)
        let contents = CommandPaletteContents(projects: [pinned, current], availableProjects: [pinned, current],
                                              preferredProject: current.id, threads: [], activeThread: UUID(),
                                              canStartScratchThread: true, sidebarProjectGroups: [scratch, pinned, current])
        XCTAssertEqual(contents.projectChoices().map(\.action), [.newThread(current.id), .newScratchThread, .newThread(pinned.id)])
    }

    func testMessageSearchRejectsSupersededQueryScopeAndSubmenuResults() throws {
        let fixture = try Fixture()
        let alpha = try fixture.openProject("Alpha")
        defer { fixture.model.terminate() }
        let threadID = try XCTUnwrap(fixture.model.conversation?.id)
        fixture.model.draft = "A pending draft"
        let contents = contents(in: fixture.model, projectID: alpha)
        var session = CommandPaletteSession()
        session.query = "orbital lantern"
        let obsolete = try XCTUnwrap(session.messageSearch(in: contents, latestMessageID: nil))
        let occurrence = TranscriptOccurrence(messageID: "old", range: NSRange(location: 0, length: 14))
        let matches = [threadID: SidebarMessageSearch.Match(occurrence: occurrence, excerpt: "orbital lantern")]
        session.receive(matches, for: obsolete)
        XCTAssertEqual(session.messageMatches(for: obsolete)?.count, 1)
        let changedTranscript = session.messageSearch(in: contents, latestMessageID: "new")
        XCTAssertNil(session.messageMatches(for: changedTranscript))
        let beta = try fixture.openProject("Beta")
        fixture.model.draft = "Another pending draft"
        let changedScope = try XCTUnwrap(session.messageSearch(in: self.contents(in: fixture.model, projectID: beta),
                                                              latestMessageID: nil))
        XCTAssertNil(session.messageMatches(for: changedScope))

        session.query = "other term"
        session.query = "orbital lantern"
        let current = try XCTUnwrap(session.messageSearch(in: contents, latestMessageID: nil))
        session.receive(matches, for: obsolete)
        XCTAssertNil(session.messageMatches(for: current))
        session.receive(matches, for: current)
        XCTAssertEqual(session.messageMatches(for: current)?.count, 1)

        XCTAssertEqual(session.select(.chooseProject), .handled)
        session.query = "orbital lantern"
        XCTAssertNil(session.messageSearch(in: contents, latestMessageID: nil))
        session.back()
        XCTAssertEqual(session.query, "orbital lantern")
        XCTAssertNil(session.messageMatches(for: session.messageSearch(in: contents, latestMessageID: nil)))

        session.query = ">orbital lantern"
        XCTAssertNil(session.messageSearch(in: contents, latestMessageID: nil))
        XCTAssertNil(contents.messageSearch(for: "la", choosingProject: false))
        XCTAssertNotNil(contents.messageSearch(for: "履歴", choosingProject: false))
    }

    func testPaletteSearchAndSelectionWithRealPiHistory() async throws {
        let environment = ProcessInfo.processInfo.environment
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let sidecar = environment["PI_PALETTE_SIDECAR"] ?? package.appendingPathComponent("Sidecar").path
        guard FileManager.default.fileExists(atPath: sidecar + "/node_modules/@earendil-works/pi-coding-agent") else {
            throw XCTSkip("Set PI_PALETTE_SIDECAR to a Sidecar directory with the bundled Pi SDK.")
        }
        let node = environment["PI_PALETTE_NODE"] ?? "/opt/homebrew/bin/node"
        guard FileManager.default.isExecutableFile(atPath: node) else {
            throw XCTSkip("Set PI_PALETTE_NODE to the absolute path of Node.")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("workspace")
        let draft = Conversation(id: UUID(), title: "My draft", isDraft: true, composerText: "Before edit")
        let older = Conversation(id: UUID(), title: "Shared thread", lastActiveAt: Date(timeIntervalSince1970: 2))
        let titled = Conversation(id: UUID(), title: "Orbital lantern by title", lastActiveAt: Date(timeIntervalSince1970: 1))
        let settled = Conversation(id: UUID(), title: "Settled", lastActiveAt: Date(), shelf: .settled)
        let archived = Conversation(id: UUID(), title: "Archived", archived: true, lastActiveAt: Date())
        let outOfScope = Conversation(id: UUID(), title: "Shared thread", lastActiveAt: Date())
        let alpha = Project(id: UUID(), path: root.appendingPathComponent("Alpha").path, title: "Alpha",
                            conversations: [draft, older, titled, settled, archived], selectedConversation: draft.id)
        let beta = Project(id: UUID(), path: root.appendingPathComponent("Beta").path, title: "Beta",
                           conversations: [outOfScope])
        let empty = Project(id: UUID(), path: root.appendingPathComponent("Empty").path, title: "Empty")
        for project in [alpha, beta, empty] {
            try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)
        }
        try WorkspaceStore(root: workspace).save(Workspace(projects: [alpha, beta, empty], selectedProject: alpha.id,
                                                           model: ModelSettings(provider: .local, model: "palette-fixture"),
                                                           welcomeCompleted: true))

        struct Seed: Decodable { let messageID: String; let abandonedID: String }
        func seed(_ project: Project, _ thread: Conversation) throws -> Seed {
            let writer = Process()
            let output = Pipe()
            writer.executableURL = URL(fileURLWithPath: node)
            writer.arguments = [package.appendingPathComponent("scripts/fixtures/palette-message-history.mjs").path,
                                sidecar, workspace.path, project.id.uuidString, thread.id.uuidString,
                                project.path, "orbital lantern"]
            writer.standardOutput = output
            writer.environment = ["PI_OFFLINE": "1", "PI_TELEMETRY": "0", "PI_CODING_AGENT_DIR": root.path]
            try writer.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            writer.waitUntilExit()
            XCTAssertEqual(writer.terminationStatus, 0)
            return try JSONDecoder().decode(Seed.self, from: data)
        }

        let history = try seed(alpha, older)
        _ = try seed(alpha, titled)
        let archiveHistory = try seed(alpha, archived)
        _ = try seed(beta, outOfScope)
        func openModel() -> WorkspaceModel {
            WorkspaceModel(root: workspace, keychainService: "palette-pi-test", readCredential: { _ in nil }) { config, cwd in
                try PiProcess(config: config, cwd: cwd, executable: URL(fileURLWithPath: node),
                              arguments: [sidecar + "/worker.mjs"])
            }
        }

        do {
            let model = openModel()
            defer { model.terminate() }
            model.draft = "Typed while editing the draft"
            var session = CommandPaletteSession()
            session.query = "\"orbital lantern\""
            let alphaContents = contents(in: model, projectID: alpha.id)
            let search = try XCTUnwrap(session.messageSearch(in: alphaContents, latestMessageID: nil))
            let matches = try await model.searchMessages(search.request)
            XCTAssertEqual(Set(matches.keys), [older.id])
            XCTAssertEqual(matches[older.id]?.messageID, history.messageID)
            XCTAssertTrue(matches[older.id]?.excerpt.contains("orbital lantern") == true)
            let groups = alphaContents.groups(for: session.query, choosingProject: false,
                                             search: search.request, matches: matches)
            XCTAssertEqual(groups.map(\.id), [.threads, .messages])
            let rows = groups.flatMap(\.rows)
            XCTAssertEqual(rows.first?.action, .openThread(titled.id, project: alpha.id))
            _ = session.handle(.down, rows: rows, repeated: false, composing: false)
            guard case .run(.openMessage(let thread, let project, let occurrence, let term)) =
                    session.handle(.select, rows: rows, repeated: false, composing: false) else {
                return XCTFail("Return should select the highlighted message result")
            }
            XCTAssertEqual(occurrence.messageID, history.messageID)
            XCTAssertEqual(occurrence.range, NSRange(location: 26, length: 15))
            XCTAssertEqual(term.text, "orbital lantern")

            let ready = expectation(description: "Real Pi reopened the selected history")
            let observation = model.$phase.first { $0 == .ready }.sink { _ in ready.fulfill() }
            model.selectConversation(thread, in: project)
            await fulfillment(of: [ready], timeout: 10)
            observation.cancel()
            XCTAssertEqual(model.messages.first?.id, occurrence.messageID)
            XCTAssertNotEqual(model.messages.last?.id, occurrence.messageID)
            XCTAssertFalse(model.messages.contains { $0.id == history.abandonedID })
            let abandoned = try XCTUnwrap(alphaContents.messageSearch(for: "palette-abandoned-branch-marker", choosingProject: false))
            let abandonedMatches = try await model.searchMessages(abandoned)
            XCTAssertTrue(abandonedMatches.isEmpty)

            let archive = contents(in: model, projectID: alpha.id, archived: true)
            let archiveSearch = try XCTUnwrap(archive.messageSearch(for: "lantern orbital", choosingProject: false))
            let archiveMatches = try await model.searchMessages(archiveSearch)
            XCTAssertEqual(Set(archiveMatches.keys), [archived.id])
            XCTAssertEqual(archiveMatches[archived.id]?.messageID, archiveHistory.messageID)

            model.selectProjectFromPalette(empty.id)
            XCTAssertEqual(model.project?.id, empty.id)
            XCTAssertEqual(model.conversation?.isDraft, true)
            model.selectProjectFromPalette(alpha.id)
            XCTAssertEqual(model.conversation?.id, older.id)
        }

        let relaunched = openModel()
        defer { relaunched.terminate() }
        relaunched.start()
        let search = try XCTUnwrap(contents(in: relaunched, projectID: alpha.id)
            .messageSearch(for: "orbital lantern", choosingProject: false))
        let matches = try await relaunched.searchMessages(search)
        XCTAssertEqual(matches[older.id]?.messageID, history.messageID)
        relaunched.selectConversation(draft.id, in: alpha.id)
        XCTAssertEqual(relaunched.draft, "Typed while editing the draft")
    }

    private func contents(in model: WorkspaceModel, projectID: UUID, archived: Bool = false) -> CommandPaletteContents {
        let projects = model.projects.filter { $0.id == projectID }
        let threads = SidebarThread.matching(in: projects, archived: archived)
            .filter(\.isListedByDefault)
        return CommandPaletteContents(projects: projects, availableProjects: projects, preferredProject: projectID,
                                      threads: threads, activeThread: model.conversation?.id, canStartScratchThread: true)
    }

    func testNewThreadUsesSingleScopeUnlessCurrentProjectWasRequested() throws {
        let fixture = try Fixture()
        defer { fixture.model.terminate() }
        let alpha = try fixture.openProject("Alpha")
        XCTAssertEqual(fixture.contents.newThreadProject(inCurrentProject: false)?.id, alpha)
        let beta = try fixture.openProject("Beta")
        let contents = fixture.contents
        XCTAssertNil(contents.newThreadProject(inCurrentProject: false))
        XCTAssertNil(contents.newThreadProject(inCurrentProject: false, sidebarScope: [alpha, beta]))
        XCTAssertEqual(contents.newThreadProject(inCurrentProject: false, sidebarScope: [alpha])?.id, alpha)
        XCTAssertEqual(contents.newThreadProject(inCurrentProject: true, sidebarScope: [alpha])?.id, beta)
        XCTAssertNil(contents.newThreadProject(inCurrentProject: false, sidebarScope: [alpha], grouped: true))
        XCTAssertEqual(contents.newThreadProject(inCurrentProject: true, sidebarScope: [alpha], grouped: true)?.id, beta)

        try FileManager.default.moveItem(at: fixture.root.appending(path: "Alpha"),
                                         to: fixture.root.appending(path: "Moved Alpha"))
        let missingFolder = fixture.contents
        XCTAssertNil(missingFolder.newThreadProject(inCurrentProject: false))
        XCTAssertNil(missingFolder.newThreadProject(inCurrentProject: false, sidebarScope: [alpha]))
        XCTAssertNil(missingFolder.newThreadProject(inCurrentProject: false, sidebarScope: [alpha, beta]))
        XCTAssertEqual(missingFolder.newThreadProject(inCurrentProject: false, sidebarScope: [beta])?.id, beta)
    }

    func testNewThreadCountsNoProjectOnceAndUsesTheViewedOrScopedGroup() throws {
        let fixture = try Fixture()
        let model = fixture.model
        defer { model.terminate() }
        model.finishWelcome()
        XCTAssertTrue(model.openNewScratchDraft())
        let first = try XCTUnwrap(model.project)
        let firstDraft = try XCTUnwrap(model.conversation)
        XCTAssertTrue(model.sidebarThreads.isEmpty)
        XCTAssertEqual(model.paletteThreads.map(\.id), [firstDraft.id])
        XCTAssertEqual(fixture.contents.newThreadProject(inCurrentProject: false)?.id, first.id)
        XCTAssertTrue(model.openNewScratchDraft())
        XCTAssertEqual(model.conversation?.id, firstDraft.id)
        model.draft = "Keep this scratch draft"
        XCTAssertTrue(model.openNewScratchDraft())
        let second = try XCTUnwrap(model.project)
        let secondDraft = try XCTUnwrap(model.conversation)
        XCTAssertNotEqual(first.path, second.path)
        XCTAssertEqual(model.sidebarProjectGroups.map(\.id), [first.id])
        XCTAssertTrue(model.newThreadReusesOpenDraft(in: first))
        model.selectConversation(firstDraft.id, in: first.id)
        model.draft = ""
        XCTAssertFalse(model.newThreadReusesOpenDraft(in: first))
        XCTAssertTrue(model.openNewScratchDraft())
        XCTAssertEqual(model.conversation?.id, secondDraft.id)
        model.selectConversation(firstDraft.id, in: first.id)
        model.draft = "Keep this scratch draft"
        model.selectConversation(secondDraft.id, in: second.id)
        XCTAssertEqual(fixture.contents.newThreadProject(inCurrentProject: false)?.id, second.id)
        let regular = try fixture.openProject("Alpha")
        let regularDraft = try XCTUnwrap(model.conversation?.id)
        model.updateSidebarScope { $0.selectOnly(first.id) }
        let scoped = model.sidebarProjectFilter.selection
        XCTAssertEqual(Set(model.sidebarThreads.map(\.id)), [firstDraft.id, secondDraft.id])
        XCTAssertEqual(fixture.contents.newThreadProject(inCurrentProject: false, sidebarScope: scoped)?.id, first.id)
        XCTAssertNil(fixture.contents.newThreadProject(inCurrentProject: false, sidebarScope: scoped, grouped: true))
        XCTAssertNil(fixture.contents.newThreadProject(inCurrentProject: false))
        XCTAssertEqual(fixture.contents.newThreadProject(inCurrentProject: true, sidebarScope: scoped)?.id, regular)
        XCTAssertTrue(model.openNewScratchDraft())
        XCTAssertEqual(model.conversation?.id, secondDraft.id)
        model.showHome()
        XCTAssertEqual(fixture.contents.localThreadProject?.isScratch, true)
        XCTAssertTrue(model.openNewScratchDraft())
        model.draft = "Keep the second draft too"
        XCTAssertTrue(model.openNewScratchDraft())
        let saved = try fixture.saved()
        XCTAssertEqual(Set(saved.projects.filter(\.isScratch).map(\.path)).count, 3)
        XCTAssertTrue(saved.projects.filter(\.isScratch).allSatisfy { $0.inSidebarScope == true })
        XCTAssertEqual(saved.projects.first { $0.id == first.id }?.conversations.first?.composerText, "Keep this scratch draft")
        XCTAssertEqual(saved.projects.first { $0.id == second.id }?.conversations.first?.composerText, "Keep the second draft too")
        XCTAssertEqual(saved.projects.first { $0.id == regular }?.selectedConversation, regularDraft)
        try model.archiveConversation(firstDraft.id, in: first.id, archived: true)
        model.showArchive = true
        XCTAssertEqual(model.sidebarThreads.map(\.id), [firstDraft.id])
        model.showArchive = false
        try model.archiveConversation(firstDraft.id, in: first.id, archived: false)
        XCTAssertTrue(model.convertScratchThread(firstDraft.id, in: first.id))
        XCTAssertEqual(model.sidebarProjectFilter.selection, [second.id])
        XCTAssertFalse(model.sidebarThreads.contains { $0.project.id == first.id })
    }

    func testNewThreadKeepsViewedWorkspaceAndResetsReturningDraftToProjectDefaults() {
        let choice = ThreadLocation.newWorktree(branch: "topic", base: "main")
        let empty = Conversation(id: UUID(), title: "New thread", location: choice, isDraft: true, worktreeStartsFromRemote: true,
                                 composerText: "  ", modelSelection: .chatGPT)
        var project = Project(id: UUID(), path: "/example", title: "Example", conversations: [empty],
                              selectedConversation: empty.id)
        project.selectNewThreadDraft(viewedThread: empty.id, startingIn: .local)
        XCTAssertEqual(project.selectedConversation, empty.id)
        XCTAssertEqual(project.conversations.first?.workingLocation, choice)
        XCTAssertEqual(project.conversations.first?.worktreeStartsFromRemote, true)

        project.selectNewThreadDraft(viewedThread: nil, startingIn: .local)
        XCTAssertEqual(project.selectedConversation, empty.id)
        XCTAssertEqual(project.conversations.first?.workingLocation, .project)
        XCTAssertNil(project.conversations.first?.worktreeStartsFromRemote)
        XCTAssertEqual(project.conversations.first?.modelSelection, empty.modelSelection)

        let checkout = ThreadLocation.worktree(path: "/prepared-checkout", base: "main")
        project.conversations[0].location = checkout
        project.selectNewThreadDraft(viewedThread: nil, startingIn: .local)
        XCTAssertNotEqual(project.selectedConversation, empty.id)
        XCTAssertEqual(project.conversations.first?.workingLocation, .project)
        XCTAssertEqual(project.conversations.last?.workingLocation, checkout)
        XCTAssertEqual(project.conversations.last?.modelSelection, empty.modelSelection)
    }

    func testNewThreadDraftsStartInTheProjectsWorkspaceSetting() throws {
        var workspace = Workspace()
        var project = Project(id: UUID(), path: "/example", title: "Example")
        let scratch = Project(id: UUID(), path: "/scratch", title: "No project", kind: .scratch)
        XCTAssertEqual(workspace.newThreadWorkspace(for: project).mode, .local)
        workspace.defaultThreadEnvMode = .worktree
        XCTAssertEqual(workspace.newThreadWorkspace(for: project), .init(mode: .worktree, startsFromRemote: true))
        XCTAssertEqual(workspace.newThreadWorkspace(for: scratch).mode, .local)
        project.threadEnvMode = .local
        XCTAssertEqual(workspace.newThreadWorkspace(for: project).mode, .local)
        workspace.defaultThreadEnvMode = nil
        project.threadEnvMode = .worktree
        workspace.newWorktreesStartFromRemote = false
        let worktree = workspace.newThreadWorkspace(for: project)
        XCTAssertEqual(worktree, .init(mode: .worktree, startsFromRemote: false))

        project.selectNewThreadDraft(viewedThread: nil, startingIn: worktree)
        let draft = try XCTUnwrap(project.conversations.first)
        XCTAssertEqual(project.selectedConversation, draft.id)
        XCTAssertEqual(draft.workingLocation,
                       .newWorktree(branch: "thread-" + draft.id.uuidString.prefix(8).lowercased(), base: ""))
        XCTAssertTrue(draft.workingLocation.awaitsDefaultBase)
        XCTAssertEqual(draft.worktreeStartsFromRemote, false)

        // The open draft keeps the workspace chosen for it; a stored one starts over in the setting.
        project.conversations[0].location = .project
        project.conversations[0].worktreeStartsFromRemote = nil
        project.selectNewThreadDraft(viewedThread: draft.id, startingIn: worktree)
        XCTAssertEqual(project.conversations[0].workingLocation, .project)
        project.selectNewThreadDraft(viewedThread: nil, startingIn: worktree)
        XCTAssertEqual(project.conversations.count, 1)
        XCTAssertEqual(project.conversations[0].workingLocation, draft.workingLocation)
        XCTAssertEqual(project.conversations[0].worktreeStartsFromRemote, false)

        var other = Project(id: UUID(), path: "/other", title: "Other")
        other.selectDraft(startingIn: worktree)
        XCTAssertTrue(try XCTUnwrap(other.conversations.first).workingLocation.awaitsDefaultBase)
        other.openSavedDraft(startingIn: .local)
        XCTAssertEqual(other.conversations.count, 1)
        XCTAssertTrue(other.conversations[0].workingLocation.awaitsDefaultBase)
    }

    func testNewThreadOnTheOpenEmptyDraftKeepsTheConnectionAndSavedWorkspace() throws {
        let fixture = try Fixture()
        let model = fixture.model
        defer { model.terminate() }
        let project = try fixture.openProject("Alpha")
        let draft = try XCTUnwrap(model.conversation?.id)
        let revision = model.repositoryRevision
        let savedAt = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: savedAt], ofItemAtPath: fixture.index.path)
        model.addConversation(in: project)
        XCTAssertEqual(model.conversation?.id, draft)
        XCTAssertEqual(model.repositoryRevision, revision)
        XCTAssertEqual(try fixture.index.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, savedAt)
    }

    func testSidebarNewThreadUsesAnotherStoredDraftWhenTwoDraftsAreEmpty() throws {
        let fixture = try Fixture()
        let model = fixture.model
        defer { model.terminate() }
        let projectID = try fixture.openProject("Alpha")
        let first = try XCTUnwrap(model.conversation?.id)
        model.draft = "First draft"
        model.addConversation(in: projectID)
        let second = try XCTUnwrap(model.conversation?.id)
        XCTAssertNotEqual(first, second)
        model.selectConversation(first, in: projectID)
        model.draft = ""

        XCTAssertFalse(model.newThreadReusesOpenDraft(in: try XCTUnwrap(model.project)))
        model.addConversation(in: projectID)
        XCTAssertEqual(model.conversation?.id, second)
        XCTAssertTrue(model.newThreadReusesOpenDraft(in: try XCTUnwrap(model.project)))
    }

    func testProjectPickerSelectsADraftInTheChosenProject() throws {
        let fixture = try Fixture()
        let model = fixture.model
        defer { model.terminate() }
        let alpha = try fixture.openProject("Alpha")
        let original = try XCTUnwrap(model.conversation?.id)
        model.draft = "Keep the Alpha draft"
        let beta = try fixture.openProject("Beta")
        let originalBetaDraft = try XCTUnwrap(model.conversation?.id)
        model.draft = "Keep the Beta draft"
        model.selectConversation(original, in: alpha)

        var commands: [WorkspaceModel.SidebarCommand] = []
        let observation = model.sidebarCommand.sink { commands.append($0) }
        defer { observation.cancel() }
        model.requestCommandPalette()
        XCTAssertEqual(commands, [.commandPalette])

        let contents = fixture.contents
        var session = CommandPaletteSession()
        let roots = contents.results(for: "", choosingProject: false)
        XCTAssertEqual(session.selected(in: roots)?.action, .newThread(alpha))
        let down = try key(kVK_DownArrow)
        let enter = try key(kVK_Return)
        XCTAssertEqual(session.handle(down, rows: roots, repeated: false, composing: false), .handled)
        XCTAssertEqual(session.selected(in: roots)?.action, .chooseProject)
        XCTAssertEqual(session.handle(enter, rows: roots, repeated: false, composing: false), .handled)

        let projects = contents.results(for: session.query, choosingProject: session.choosingProject)
        XCTAssertEqual(session.selected(in: projects)?.action, .newThread(alpha))
        let up = try key(kVK_UpArrow)
        XCTAssertEqual(session.handle(up, rows: projects, repeated: false, composing: false), .handled)
        XCTAssertEqual(session.selected(in: projects)?.action, .newThread(beta))
        XCTAssertEqual(session.handle(enter, rows: projects, repeated: true, composing: false), .handled)
        XCTAssertEqual(session.handle(enter, rows: projects, repeated: false, composing: true), .ignored)
        guard case .run(.newThread(let target)) = session.handle(enter, rows: projects, repeated: false, composing: false) else {
            return XCTFail("Return should select the highlighted project.")
        }
        model.addConversation(in: target)

        XCTAssertEqual(model.project?.id, beta)
        let newDraft = try XCTUnwrap(model.conversation?.id)
        XCTAssertNotEqual(newDraft, originalBetaDraft)
        XCTAssertEqual(model.conversation?.isDraft, true)
        XCTAssertEqual(model.draft, "")
        let saved = try fixture.saved()
        XCTAssertEqual(saved.activeProject?.id, beta)
        XCTAssertEqual(saved.activeProject?.conversations.map(\.id), [newDraft, originalBetaDraft])
        XCTAssertEqual(saved.activeProject?.conversations.last?.composerText, "Keep the Beta draft")
        XCTAssertEqual(saved.projects.first { $0.id == alpha }?.conversations.first { $0.id == original }?.composerText,
                       "Keep the Alpha draft")
    }

    func testBackRestoresQueryAndEscapeLeavesWorkspaceUnchanged() throws {
        let fixture = try Fixture()
        let project = try fixture.openProject("Alpha")
        let model = fixture.model
        defer { model.terminate() }
        let thread = model.conversation?.id
        model.draft = "  Unsent text  "
        XCTAssertTrue(model.savePendingComposer())
        let before = try Data(contentsOf: fixture.index)

        var session = CommandPaletteSession()
        session.query = "choose project"
        let roots = fixture.contents.results(for: session.query, choosingProject: false)
        XCTAssertEqual(session.handle(try key(kVK_Return), rows: roots, repeated: false, composing: false), .handled)
        XCTAssertTrue(session.choosingProject)
        XCTAssertEqual(session.query, "")
        let backspace = try key(kVK_Delete)
        XCTAssertEqual(session.handle(backspace, rows: [], repeated: true, composing: false), .ignored)
        XCTAssertEqual(session.handle(backspace, rows: [], repeated: false, composing: false), .handled)
        XCTAssertFalse(session.choosingProject)
        XCTAssertEqual(session.query, "choose project")
        let escape = try key(kVK_Escape)
        XCTAssertEqual(session.handle(escape, rows: roots, repeated: false, composing: false), .close)
        XCTAssertEqual(model.project?.id, project)
        XCTAssertEqual(model.conversation?.id, thread)
        XCTAssertEqual(model.draft, "  Unsent text  ")
        XCTAssertEqual(try Data(contentsOf: fixture.index), before)
    }

    func testProjectAndThreadSearchUseTheScopedWorkspaceRecords() throws {
        let fixture = try Fixture()
        let alpha = try fixture.openProject("Alpha")
        let model = fixture.model
        defer { model.terminate() }
        let thread = try XCTUnwrap(model.conversation?.id)
        model.renameConversation(thread, in: alpha, title: "Investigate cache")
        model.draft = "Keep Alpha visible"
        _ = try fixture.openProject("Beta")
        var filter = SidebarProjectFilter()
        filter.selectOnly(alpha)
        let projects = filter.projects(in: model.projects)
        let contents = CommandPaletteContents(
            projects: projects, availableProjects: projects, preferredProject: model.project?.id,
            threads: SidebarThread.matching(in: projects, archived: false),
            activeThread: model.conversation?.id, canStartScratchThread: true
        )
        XCTAssertEqual(contents.results(for: "cAchE", choosingProject: false).map(\.action),
                       [.openThread(thread, project: alpha)])
        XCTAssertEqual(contents.results(for: "Alpha", choosingProject: false).first?.action, .openProject(alpha))
        XCTAssertFalse(contents.results(for: ">Alpha", choosingProject: false).contains { $0.action == .openProject(alpha) })
        XCTAssertTrue(contents.results(for: "Beta", choosingProject: true).isEmpty)
        XCTAssertFalse(contents.commands.contains { $0.title == "Search threads" })
    }

    private func key(_ code: Int) throws -> CommandPaletteSession.Key {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code)
        ))
        return try XCTUnwrap(CommandPaletteSession.Key(event))
    }

    @MainActor
    private final class Fixture {
        let root: URL
        let model: WorkspaceModel
        var index: URL { model.root.appendingPathComponent("workspace.json") }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            model = WorkspaceModel(root: root.appendingPathComponent("workspace"), keychainService: "palette-tests",
                                   readCredential: { _ in "palette-fixture-key" }) { config, cwd in
                try PiProcess(config: config, cwd: cwd, executable: URL(fileURLWithPath: "/bin/sh"),
                              arguments: ["-c", Self.helper])
            }
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func openProject(_ name: String) throws -> UUID {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            try model.openProject(url)
            return try XCTUnwrap(model.project?.id)
        }

        func saved() throws -> Workspace {
            try JSONDecoder().decode(Workspace.self, from: Data(contentsOf: index))
        }

        var contents: CommandPaletteContents {
            CommandPaletteContents(
                projects: model.projects, availableProjects: model.projects.filter(\.folderIsAvailable), preferredProject: model.project?.id,
                threads: [], activeThread: model.conversation?.id, canStartScratchThread: model.canStartScratchThread,
                defaultProject: model.defaultNewThreadProjectID,
                activeScratchProject: model.project.flatMap { $0.isScratch ? $0 : nil },
                sidebarProjectGroups: model.sidebarProjectGroups
            )
        }

        private static let helper = #"""
            while IFS= read -r command; do
                case "$command" in
                    *'"type":"open"'*) printf '{"type":"ready","messages":[]}\n' ;;
                esac
            done
            """#
    }
}

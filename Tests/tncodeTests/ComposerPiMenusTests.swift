import AppKit
import XCTest
@testable import tncode

/// Pi's commands, skills, threads and pull requests in the composer menus, and the events Pi sends for them.
@MainActor
final class ComposerPiMenusTests: XCTestCase {
    private let piCommands = [
        PiCommand(name: "compact", description: "Summarize the conversation and reduce context usage", source: .builtin),
        PiCommand(name: "deploy", description: "Deploy the app", source: .extension),
        PiCommand(name: "review", description: nil, source: .prompt),
        PiCommand(name: "skill:pdf", description: "Read PDF files", source: .skill, scope: "user"),
        PiCommand(name: "skill:lint", description: "Lint the project", source: .skill, scope: "project"),
        PiCommand(name: "skill:pdf", description: "Duplicate", source: .skill, scope: "project"),
    ]

    func testSlashMenuListsPiCommandsThenSkillsAndOnlySkillsAwayFromTheStart() {
        func ids(_ query: String, atStart: Bool = true, canClear: Bool = false) -> [String] {
            ComposerCommandItem.commands(matching: query, atPromptStart: atStart, sideChat: .init(available: true),
                                         canClear: canClear, piCommands: piCommands).map(\.id)
        }
        XCTAssertEqual(ids("", canClear: true), [
            "slash:model", "slash:side", "slash:btw", "slash:clear",
            "pi:builtin:compact", "pi:extension:deploy", "pi:prompt:review", "skill:pdf", "skill:lint",
        ])
        XCTAssertEqual(ids("", atStart: false, canClear: true), ["slash:model", "skill:pdf", "skill:lint"])
        XCTAssertEqual(ids("dep"), ["pi:extension:deploy"])
        XCTAssertEqual(ids("skill"), ["skill:lint", "skill:pdf"])
        XCTAssertEqual(ids("skill:pd"), ["skill:pdf"])
        XCTAssertEqual(ids("clear"), [])
        XCTAssertEqual(ids("clear", canClear: true), ["slash:clear"])

        let items = ComposerCommandItem.commands(matching: "", atPromptStart: true, sideChat: .init(),
                                                 piCommands: piCommands)
        XCTAssertEqual(items.first { $0.id == "pi:prompt:review" }?.description, String(localized: "Run provider command"))
        XCTAssertEqual(items.first { $0.id == "pi:builtin:compact" }?.label, "/compact")
        guard case .skill(let skill, true)? = items.first(where: { $0.id == "skill:pdf" })?.kind else {
            return XCTFail("The slash menu lists Pi's skills.")
        }
        XCTAssertEqual(skill.description, "Read PDF files")
        XCTAssertEqual(skill.badge(withSkillSuffix: false), String(localized: "Personal"))
    }

    func testDollarMenuSearchesSkillsLikeT3() {
        func ids(_ query: String) -> [String] {
            ComposerCommandItem.skills(matching: query, piCommands: piCommands).map(\.id)
        }
        XCTAssertEqual(ids(""), ["skill:pdf", "skill:lint"])
        XCTAssertEqual(ids("li"), ["skill:lint"])
        // The description and scope match after the name.
        XCTAssertEqual(ids("project"), ["skill:lint"])
        XCTAssertEqual(ids("zzz"), [])
        let lint = ComposerCommandItem.skills(matching: "lint", piCommands: piCommands)[0]
        guard case .skill(let skill, false) = lint.kind else { return XCTFail("The $ menu lists skills.") }
        XCTAssertEqual(skill.badge(withSkillSuffix: true), String(localized: "Project Skill"))
    }

    /// Claude's and Codex's skills carry their own scopes and paths; T3 Code badges them by both.
    func testSkillBadgesFollowT3SourceKinds() {
        func skill(_ scope: String?, path: String? = nil) -> ComposerSkill? {
            ComposerSkill(PiCommand(name: "skill:x", source: .skill, scope: scope, path: path))
        }
        let cases: [(ComposerSkill?, ComposerSkill.Source, String, String, LucideGlyph)] = [
            (skill("repo"), .repo, String(localized: "Repo"), String(localized: "Repo Skill"), .folder),
            (skill("project"), .project, String(localized: "skill.source.project", defaultValue: "Project"),
             String(localized: "Project Skill"), .folder),
            (skill("user"), .personal, String(localized: "Personal"), String(localized: "Personal Skill"), .userRound),
            (skill("system"), .system, String(localized: "System"), String(localized: "System Skill"), .settings),
            (skill("user", path: "/Users/me/.codex/plugins/cache/tools/skills/x/SKILL.md"), .app,
             String(localized: "App"), String(localized: "App Skill"), .blocks),
            (skill(nil), .other, String(localized: "Provider"), String(localized: "Provider Skill"), .package),
        ]
        for (skill, source, badge, suffixed, icon) in cases {
            XCTAssertEqual(skill?.source, source)
            XCTAssertEqual(skill?.badge(withSkillSuffix: false), badge)
            XCTAssertEqual(skill?.badge(withSkillSuffix: true), suffixed)
            XCTAssertEqual(skill?.badgeIcon, icon)
        }
    }

    func testAtMenuOffersAtMostFiveThreadsForAQueryBestFirst() {
        let now = Date()
        let threads = (0..<7).map { index in
            ComposerThreadMention(id: UUID(), projectID: UUID(), title: "Login fix \(index)",
                                  lastActive: now.addingTimeInterval(Double(index)))
        } + [ComposerThreadMention(id: UUID(), projectID: UUID(), title: "Fix login", lastActive: nil)]
        XCTAssertEqual(ComposerCommandItem.threads(matching: "", in: threads), [])
        let found = ComposerCommandItem.threads(matching: "login", in: threads)
        XCTAssertEqual(found.count, 5)
        // Prefix matches first, the most recent among them first; a match later in the title after them.
        XCTAssertEqual(found.map(\.label), ["Login fix 6", "Login fix 5", "Login fix 4", "Login fix 3", "Login fix 2"])
        // The whole phrase first, then titles with every word.
        XCTAssertEqual(ComposerCommandItem.threads(matching: "fix login", in: threads).first?.label, "Fix login")
        XCTAssertEqual(found[0].description, String(localized: "thread.searchResult", defaultValue: "Thread"))
    }

    func testAtMenuFindsTitlesThatSpellTheQueryFromPiecesInOrder() {
        let now = Date()
        func thread(_ title: String, age: Double) -> ComposerThreadMention {
            ComposerThreadMention(id: UUID(), projectID: UUID(), title: title, lastActive: now.addingTimeInterval(-age))
        }
        let search = thread("@ でスレッドを検索するとき、長くなると引っかからなくなる", age: 1)
        let color = thread("スレッド添付あとの文字が色が変わる", age: 2)
        let whole = thread("スレッド検索の改善", age: 3)
        let english = thread("Search the code", age: 4)
        func labels(_ query: String) -> [String] {
            ComposerCommandItem.threads(matching: query, in: [search, color, whole, english]).map(\.label)
        }
        // A title holding the query whole comes first, though older.
        XCTAssertEqual(labels("スレッド検索"), [whole.title, search.title])
        XCTAssertEqual(labels("スレッド検索するとき長く"), [search.title])
        // A single ideograph is a piece; the last piece may be the one character typed so far.
        XCTAssertEqual(labels("添付色変わる"), [color.title])
        XCTAssertEqual(labels("スレッド検"), [whole.title, search.title])
        // A lone kana or letter between pieces is not.
        XCTAssertEqual(labels("スの検索"), [])
        XCTAssertEqual(labels("src"), [])
        // Each word of a phrase, in any order.
        XCTAssertEqual(labels("変わる スレッド文字"), [color.title])
    }

    func testMentionsEscapeTheirLabels() throws {
        XCTAssertEqual(ComposerThreadMention.text(title: "Fix [auth] \\ flow", link: "tncode://thread/v1/x"),
                       #"[Fix \[auth\] \\ flow](tncode://thread/v1/x)"#)
        let pullRequest = ComposerPullRequest(number: 42, title: "Use [brackets]",
                                              url: try XCTUnwrap(URL(string: "https://github.com/o/r/pull/42")),
                                              state: "OPEN", isDraft: false)
        XCTAssertEqual(pullRequest.mention, #"[#42 Use \[brackets\]](https://github.com/o/r/pull/42)"#)
    }

    func testUserTranscriptShowsThreadTitles() throws {
        let link = ThreadLink(workspaceID: UUID(), root: FileManager.default.temporaryDirectory,
                              projectID: UUID(), threadID: UUID())
        let title = #"確認 [login] \ 🧪"#
        let mention = ComposerThreadMention.text(title: title, link: link.text)
        let source = "Compare \(mention)\nwith [readme](https://example.com)"
        let rendered = TranscriptText.rendered(source, role: .user)

        XCTAssertEqual(String(rendered.characters), "Compare \(title)\nwith [readme](https://example.com)")
        XCTAssertEqual(rendered.runs.compactMap(\.link).map(\.absoluteString), [link.text])
    }

    func testComposerEditsThreadMentionsAsOneItemAndRetainsTheirLink() throws {
        let link = ThreadLink(workspaceID: UUID(), root: FileManager.default.temporaryDirectory,
                              projectID: UUID(), threadID: UUID())
        let title = #"確認 [login] \ 🧪"#
        let mention = ComposerThreadMention.text(title: title, link: link.text)
        let field = ComposerTextField.Field()
        field.font = T3Typography().promptNSFont
        let editor = ComposerTextField.Editor()
        editor.owner = field
        editor.string = "See @login"
        let query = NSRange(location: 4, length: 6)

        XCTAssertTrue(editor.replaceCommand(in: query, with: mention + " "))
        XCTAssertEqual(editor.string.utf16.count, 6)
        XCTAssertEqual(editor.draftText, "See \(mention) ")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 6, length: 0))

        let text = editor.attributedString()
        let attachment = try XCTUnwrap(text.attribute(.attachment, at: 4, effectiveRange: nil) as? NSTextAttachment)
        XCTAssertEqual((attachment.attachmentCell as? NSCell)?.image?.accessibilityDescription, title)
        field.attributedStringValue = text
        XCTAssertEqual(field.draftText, "See \(mention) ")

        editor.setSelectedRange(NSRange(location: 5, length: 0))
        editor.deleteBackward(nil)
        XCTAssertEqual(editor.draftText, "See  ")
    }

    /// Copy and Cut write the types the editor offers for its selection. With none, Copy empties the clipboard.
    func testComposerCopiesItsSelectionAsPlainTextAndAMentionAsItsSource() throws {
        let link = ThreadLink(workspaceID: UUID(), root: FileManager.default.temporaryDirectory,
                              projectID: UUID(), threadID: UUID())
        let mention = ComposerThreadMention.text(title: "Login", link: link.text)
        let field = ComposerTextField.Field()
        field.font = T3Typography().promptNSFont
        let editor = ComposerTextField.Editor()
        editor.owner = field
        editor.string = "コピーする文 and more"
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        editor.setSelectedRange(NSRange(location: 0, length: 6))
        XCTAssertFalse(editor.writablePasteboardTypes.isEmpty)
        XCTAssertTrue(editor.writeSelection(to: board, types: editor.writablePasteboardTypes))
        XCTAssertEqual(board.string(forType: .string), "コピーする文")

        editor.string = "See @login"
        XCTAssertTrue(editor.replaceCommand(in: NSRange(location: 4, length: 6), with: mention + " "))
        editor.setSelectedRange(NSRange(location: 0, length: editor.string.utf16.count))
        XCTAssertTrue(editor.writeSelection(to: board, types: editor.writablePasteboardTypes))
        XCTAssertEqual(board.string(forType: .string), "See \(mention) ")
        XCTAssertNil(board.data(forType: .rtf))
        XCTAssertNil(board.data(forType: .rtfd))
    }

    func testTypingAfterThreadMentionKeepsComposerTextColor() throws {
        let link = ThreadLink(workspaceID: UUID(), root: FileManager.default.temporaryDirectory,
                              projectID: UUID(), threadID: UUID())
        let mention = ComposerThreadMention.text(title: "Login", link: link.text)
        let field = ComposerTextField.Field()
        field.font = T3Typography().promptNSFont
        let color = NSColor.white
        field.textColor = color
        let editor = ComposerTextField.Editor()
        editor.owner = field
        editor.string = "@login"
        editor.textColor = color
        editor.setSelectedRange(NSRange(location: 6, length: 0))

        XCTAssertTrue(editor.replaceCommand(in: NSRange(location: 0, length: 6), with: mention + " "))
        editor.insertNewlineIgnoringFieldEditor(nil)
        editor.insertText("モックが見えない", replacementRange: editor.selectedRange())

        XCTAssertEqual(editor.draftText, "\(mention) \nモックが見えない")
        let text = editor.attributedString()
        XCTAssertEqual(text.attribute(.foregroundColor, at: text.length - 1, effectiveRange: nil) as? NSColor, color)
    }

    func testHashMenuReadsPullRequestsAfterAPauseAndExplainsAnEmptyList() async throws {
        let menu = ComposerCommandMenu()
        XCTAssertEqual(open(menu, "#").emptyText, String(localized: "Pull requests are not available for this project."))

        var queries: [String] = []
        var fails = false
        let url = try XCTUnwrap(URL(string: "https://github.com/o/r/pull/7"))
        menu.context.pullRequests = .repository(key: "/repo") { query in
            queries.append(query)
            if fails { throw WorkspaceError("offline") }
            return query == "nothing" ? [] : [ComposerPullRequest(number: 7, title: "Seven", url: url, state: "MERGED", isDraft: false)]
        }
        menu.reset(text: "")
        open(menu, "#")
        XCTAssertTrue(menu.isLoading)
        XCTAssertEqual(menu.emptyText, String(localized: "Finding pull request..."))
        try await settle(menu)
        XCTAssertEqual(menu.items.map(\.label), ["#7"])
        XCTAssertEqual(queries, [""])

        open(menu, "#nothing")
        try await settle(menu)
        XCTAssertEqual(menu.items, [])
        XCTAssertEqual(menu.emptyText, String(localized: "No pull request matches \("nothing")."))
        // A query already read is not read again while the menu stays open.
        open(menu, "#")
        XCTAssertEqual(menu.items.map(\.label), ["#7"])
        XCTAssertEqual(queries, ["", "nothing"])

        menu.dismiss()
        menu.reset(text: "")
        fails = true
        open(menu, "#")
        try await settle(menu)
        XCTAssertEqual(menu.emptyText, String(localized: "Pull requests could not be read for this project."))
    }

    func testDollarMenuWithoutSkillsPointsToTheSlashMenu() {
        let menu = ComposerCommandMenu()
        open(menu, "$")
        XCTAssertEqual(menu.items, [])
        XCTAssertEqual(menu.emptyText, String(localized: "No skills found. Try / to browse provider commands."))
        menu.context.piCommands = piCommands
        let refreshed = expectation(description: "The open menu lists the skills.")
        DispatchQueue.main.async { refreshed.fulfill() }
        wait(for: [refreshed], timeout: 1)
        XCTAssertEqual(menu.items.map(\.id), ["skill:pdf", "skill:lint"])
    }

    func testPiEventsDecodeCommandsNoticesStatusAndHandledTurns() throws {
        func decode(_ json: String) throws -> PiEvent {
            try JSONDecoder().decode(PiEvent.self, from: Data(json.utf8))
        }
        guard case .ready(_, _, let commands) = try decode("""
        {"type":"ready","messages":[],"commands":[{"name":"compact","source":"builtin"},
         {"name":"skill:pdf","description":"Read PDFs","source":"skill","scope":"user"},{"name":"x","source":"later"},
         {"name":"skill:review","source":"skill","scope":"repo","path":"/repo/.codex/skills/review/SKILL.md"}]}
        """) else { return XCTFail("ready") }
        XCTAssertEqual(commands.map(\.name), ["compact", "skill:pdf", "skill:review"])
        XCTAssertEqual(commands[1].skillName, "pdf")
        XCTAssertEqual(commands[2].path, "/repo/.codex/skills/review/SKILL.md")
        guard case .ready(_, _, let none) = try decode(#"{"type":"ready","messages":[]}"#) else { return XCTFail("ready") }
        XCTAssertEqual(none, [])

        guard case .notice(let notice) = try decode(#"{"type":"notice","level":"warning","code":"projectUntrusted","text":"/repo"}"#)
        else { return XCTFail("notice") }
        XCTAssertEqual(notice.level, .warning)
        XCTAssertTrue(notice.message.contains("/repo"))
        guard case .notice(let plain) = try decode(#"{"type":"notice","level":"info","text":"Indexed"}"#) else { return XCTFail("notice") }
        XCTAssertEqual(plain.message, "Indexed")

        guard case .extensionStatus("index", nil) = try decode(#"{"type":"extensionStatus","key":"index","text":null}"#)
        else { return XCTFail("status") }
        guard case .toolApprovalEnded("R") = try decode(#"{"type":"toolApprovalEnded","requestID":"R"}"#) else { return XCTFail("ended") }
        let turn = UUID()
        guard case .finished(turn, let messages, nil, true) = try decode(#"{"type":"finished","turnID":"\#(turn)","messages":[],"handled":true}"#),
              messages.isEmpty else { return XCTFail("finished") }

        guard case .toolApproval(let approval) = try decode("""
        {"type":"toolApproval","threadID":"\(UUID())","turnID":"\(turn)","requestID":"Q","tool":"extension","title":"Deploy now?","details":""}
        """) else { return XCTFail("approval") }
        XCTAssertEqual(approval.heading, "Deploy now?")

        let scope = #"{"threadID":"\#(UUID())","turnID":"\#(turn)","requestID":"\#(UUID())"}"#
        guard case .agentQuestion(let question) = try decode("""
        {"type":"agentQuestion","source":"extension","scope":\(scope),"questions":[{"id":"1","header":"Question",
         "prompt":"Pick","multiSelect":false,"options":[{"label":"Submit empty value","description":"Send an empty string to the extension."}]}]}
        """) else { return XCTFail("question") }
        XCTAssertEqual(question.questions[0].header, String(localized: "Question"))
        XCTAssertEqual(question.questions[0].options[0].label, String(localized: "Submit empty value"))
    }

    func testClearArmsAFreshContextForTheNextMessageOnly() throws {
        let fixture = try PiMenusFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open(history: [ChatMessage(id: "u1", role: .user, text: "Earlier")])
        defer { model.shutdown() }
        XCTAssertTrue(model.canClearContext)

        model.draft = " /clear "
        model.send()
        XCTAssertTrue(model.freshSessionArmed)
        XCTAssertEqual(model.draft, "")
        XCTAssertTrue(fixture.worker.prompts.isEmpty)
        model.disarmFreshSession()
        XCTAssertFalse(model.freshSessionArmed)

        model.armFreshSession()
        model.draft = "Start over"
        model.send()
        XCTAssertEqual(fixture.worker.prompts.last?.freshContext, true)
        XCTAssertFalse(model.freshSessionArmed)
        fixture.worker.emit(.finished(turnID: try XCTUnwrap(fixture.worker.prompts.last?.turnID),
                                      [ChatMessage(id: "u2", role: .user, text: "Start over")], error: nil))
        model.draft = "Next"
        model.send()
        XCTAssertNil(fixture.worker.prompts.last?.freshContext)
    }

    func testHandledCommandsClearTheComposerAndExtensionEventsReachTheThread() throws {
        let fixture = try PiMenusFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open(commands: [PiCommand(name: "deploy", source: .extension)])
        defer { model.shutdown() }
        XCTAssertEqual(model.piCommands(in: model.workingDirectory).map(\.name), ["deploy"])

        model.draft = "/deploy staging"
        model.send()
        let prompt = try XCTUnwrap(fixture.worker.prompts.last)
        fixture.worker.emit(.notice(PiNotice(level: .info, text: "Deployed")))
        fixture.worker.emit(.extensionStatus(key: "deploy", text: "Watching"))
        XCTAssertEqual(model.extensionStatuses, [ExtensionStatus(key: "deploy", text: "Watching")])
        let approval = ToolApproval(requestID: "R", threadID: fixture.thread, turnID: prompt.turnID, tool: "extension",
                                    details: "", title: "Roll back?")
        fixture.worker.emit(.toolApproval(approval))
        XCTAssertEqual(model.pendingToolApproval?.requestID, "R")
        fixture.worker.emit(.toolApprovalEnded(requestID: "R"))
        XCTAssertNil(model.pendingToolApproval)
        fixture.worker.emit(.finished(turnID: prompt.turnID, [], error: nil, handled: true))
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(model.threadNotices[fixture.thread]?.map(\.notice.message), ["Deployed"])
        fixture.worker.emit(.extensionStatus(key: "deploy", text: nil))
        XCTAssertEqual(model.extensionStatuses, [])
    }

    func testMentionedThreadsGoAlongForPiToRead() throws {
        let fixture = try PiMenusFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let open = try XCTUnwrap(fixture.worker.commands.first as? OpenConversation)
        // Every other thread, archived ones too: a message may mention a thread that was archived since.
        XCTAssertTrue(open.readableThreads?.contains { $0.threadID == fixture.other } == true)
        XCTAssertFalse(open.readableThreads?.contains { $0.threadID == fixture.thread } == true)

        let candidates = model.composerThreadCandidates(excluding: fixture.thread)
        XCTAssertEqual(candidates.map(\.title), ["Other thread"])
        let mention = try XCTUnwrap(model.composerThreadMention(candidates[0]))
        XCTAssertTrue(mention.hasPrefix("[Other thread](\(ThreadLink.scheme)://thread/v1/"))
        model.draft = "Compare with \(mention) and \(mention)"
        model.send()
        let contexts = try XCTUnwrap(fixture.worker.prompts.last?.threadContexts)
        XCTAssertEqual(contexts.map(\.threadID), [fixture.other])
        XCTAssertEqual(contexts[0].title, "Other thread")
        XCTAssertTrue(contexts[0].sessionDir.hasSuffix(fixture.other.uuidString.lowercased())
                      || contexts[0].sessionDir.contains(fixture.other.uuidString))
    }

    func testTheInstanceLaunchArgumentsGoWithEachOpen() throws {
        let fixture = try PiMenusFixture(providers: #"{"local": {"launchArgs": "--approve --skill 'team skills'"}}"#)
        defer { fixture.cleanUp() }
        let model = fixture.open()
        defer { model.shutdown() }
        let open = try XCTUnwrap(fixture.worker.commands.first as? OpenConversation)
        XCTAssertEqual(open.launchArgs, ["--approve", "--skill", "team skills"])

        // A value saved before a check refused it stops the thread from opening, with the reason.
        try model.updateProviderPreferences(.local) { $0.launchArgs = "--model other" }
        model.connect()
        XCTAssertEqual(model.error, PiLaunchArguments.Problem.controlled("--model").message)
    }

    @discardableResult
    private func open(_ menu: ComposerCommandMenu, _ text: String) -> ComposerCommandMenu {
        menu.update(text: text, selection: NSRange(location: text.utf16.count, length: 0))
        return menu
    }

    private func settle(_ menu: ComposerCommandMenu) async throws {
        for _ in 0..<200 where menu.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(menu.isLoading)
    }
}

@MainActor
private final class PiMenusFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    let thread = UUID()
    let other = UUID()
    let project = UUID()
    private(set) var worker = PiMenusWorker()

    init(providers: String = "{}") throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("""
        {
          "providers": \(providers),
          "projects": [{
            "id": "\(project)", "path": "\(root.path)", "title": "Fixture", "allowEdits": false,
            "selectedConversation": "\(thread)", "conversations": [
              {"id": "\(thread)", "title": "Current", "archived": false},
              {"id": "\(other)", "title": "Other thread", "archived": false},
              {"id": "\(UUID())", "title": "Archived", "archived": true}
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

    func open(history: [ChatMessage] = [], commands: [PiCommand] = []) -> WorkspaceModel {
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.pi-menus.fixture",
                                   credentialExists: { _ in true }, readCredential: { _ in "key" }, makeProcess: { _, _ in
            self.worker = PiMenusWorker()
            return self.worker
        })
        model.connect()
        worker.emit(.ready(history, commands: commands))
        return model
    }
}

@MainActor
private final class PiMenusWorker: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private(set) var commands: [any Encodable] = []

    var prompts: [SendPrompt] { commands.compactMap { $0 as? SendPrompt } }

    func send(_ command: any Encodable) throws { commands.append(command) }
    func close() {
        onEvent = nil
        onClose = nil
    }
    func emit(_ event: PiEvent) { onEvent?(event) }
}

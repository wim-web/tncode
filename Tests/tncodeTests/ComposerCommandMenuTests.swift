import AppKit
import Carbon
import XCTest
@testable import tncode

@MainActor
final class ComposerCommandMenuTests: XCTestCase {
    func testTriggerIsTheAtOrSlashWordBeforeTheCaret() {
        func detect(_ text: String, _ cursor: Int? = nil) -> ComposerTrigger? {
            ComposerTrigger.detect(in: text, cursor: cursor ?? text.utf16.count)
        }
        XCTAssertEqual(detect("@"), ComposerTrigger(kind: .path, query: "", range: NSRange(location: 0, length: 1)))
        XCTAssertEqual(detect("see @src/Ap"),
                       ComposerTrigger(kind: .path, query: "src/Ap", range: NSRange(location: 4, length: 7)))
        XCTAssertEqual(detect("/mo"), ComposerTrigger(kind: .slashCommand, query: "mo", range: NSRange(location: 0, length: 3)))
        XCTAssertEqual(detect("fix\n/si"),
                       ComposerTrigger(kind: .slashCommand, query: "si", range: NSRange(location: 4, length: 3)))
        // T3 Code 0.1.13 ends a word at a full-width space too.
        XCTAssertEqual(detect("確認　@re")?.range, NSRange(location: 3, length: 3))
        XCTAssertEqual(detect("/model now", 3)?.query, "mo")
        // A second slash, even after the caret, makes the word a path.
        XCTAssertNil(detect("/usr/bin"))
        XCTAssertNil(detect("/mo/x", 3))
        XCTAssertNil(detect("mail@example.com"))
        XCTAssertNil(detect("@src ", 5))
        XCTAssertNil(detect("😀@a", 0))
    }

    func testDollarWordsAreSkillsAndHashWordsArePullRequests() {
        func detect(_ text: String, _ cursor: Int? = nil) -> ComposerTrigger? {
            ComposerTrigger.detect(in: text, cursor: cursor ?? text.utf16.count)
        }
        XCTAssertEqual(detect("$"), ComposerTrigger(kind: .skill, query: "", range: NSRange(location: 0, length: 1)))
        XCTAssertEqual(detect("use $rev"), ComposerTrigger(kind: .skill, query: "rev", range: NSRange(location: 4, length: 4)))
        // Any currency sign starts a skill word; an amount does not (composerTrigger.ts isCurrencyAmountQuery).
        XCTAssertEqual(detect("€pdf")?.kind, .skill)
        XCTAssertNil(detect("costs $5"))
        XCTAssertNil(detect("$1.2k"))
        XCTAssertNil(detect("$40,000."))

        XCTAssertEqual(detect("#"), ComposerTrigger(kind: .pullRequest, query: "", range: NSRange(location: 0, length: 1)))
        XCTAssertEqual(detect("see #12"), ComposerTrigger(kind: .pullRequest, query: "12", range: NSRange(location: 4, length: 3)))
        // After an opening bracket the `#` still starts the query, and the range covers only `#` and the query.
        XCTAssertEqual(detect("(#fix-lo"), ComposerTrigger(kind: .pullRequest, query: "fix-lo", range: NSRange(location: 1, length: 7)))
        XCTAssertNil(detect("a#12"))
        XCTAssertNil(detect("#12.5"))
        // A word that starts with `@` or a currency sign stays that word, as in T3 Code.
        XCTAssertEqual(detect("@#1")?.kind, .path)
        XCTAssertEqual(detect("$#1")?.kind, .skill)
    }

    func testSlashCommandsFollowThePromptPositionSideChatsAndQuery() {
        let sideChats = ComposerSideChatAvailability(available: true)
        func ids(_ query: String, atStart: Bool = true, sideChat: ComposerSideChatAvailability = sideChats) -> [String] {
            ComposerCommandItem.commands(matching: query, atPromptStart: atStart, sideChat: sideChat).map(\.id)
        }
        XCTAssertEqual(ids(""), ["slash:model", "slash:side", "slash:btw"])
        XCTAssertEqual(ids("", atStart: false), ["slash:model"])
        XCTAssertEqual(ids("", sideChat: .init()), ["slash:model"])
        XCTAssertEqual(ids("mo"), ["slash:model"])
        // "/side" in /btw's description matches after the command itself.
        XCTAssertEqual(ids("si"), ["slash:side", "slash:btw"])
        XCTAssertEqual(ids("/btw"), ["slash:btw"])
        XCTAssertEqual(ids("zzz"), [])

        let pending = ComposerSideChatAvailability(available: true, disabledReason: "Not yet.")
        let items = ComposerCommandItem.commands(matching: "", atPromptStart: true, sideChat: pending)
        XCTAssertEqual(items.dropFirst().map(\.description), ["Not yet.", "Not yet."])
        XCTAssertEqual(items.map(\.label), ["/model", "/side", "/btw"])
    }

    func testSearchScoresMatchT3Ranking() {
        XCTAssertEqual(SearchScore.match("model", "model", exact: 0, prefix: 2), 0)
        XCTAssertEqual(SearchScore.match("model", "mo", exact: 0, prefix: 2), 5)
        XCTAssertEqual(SearchScore.match("same as /side", "si", exact: 20, prefix: 22, boundary: 24, includes: 26), 53)
        XCTAssertEqual(SearchScore.match("model", "ml", exact: 0, fuzzy: 100), 115)
        XCTAssertNil(SearchScore.match("model", "x", exact: 0, prefix: 2, boundary: 4, includes: 6, fuzzy: 100))
    }

    func testEditsOpenTheMenuCaretMovesOnlyCloseItAndEscapeClosesTheWord() throws {
        let menu = ComposerCommandMenu()
        menu.context.sideChat = .init(available: true)
        menu.update(text: "/", selection: NSRange(location: 1, length: 0))
        XCTAssertEqual(menu.trigger?.kind, .slashCommand)
        XCTAssertEqual(menu.activeID, "slash:model")
        XCTAssertTrue(menu.handleKey(try key(kVK_DownArrow)))
        XCTAssertEqual(menu.activeID, "slash:side")
        XCTAssertTrue(menu.handleKey(try key(kVK_UpArrow)))
        XCTAssertTrue(menu.handleKey(try key(kVK_UpArrow)))
        XCTAssertEqual(menu.activeID, "slash:btw")
        // Shift and other modifiers leave the keys to the composer.
        XCTAssertFalse(menu.handleKey(try key(kVK_DownArrow, modifiers: .shift)))
        XCTAssertFalse(menu.handleKey(try key(kVK_Return, modifiers: .command)))

        // A new query highlights its first row again.
        menu.update(text: "/b", selection: NSRange(location: 2, length: 0))
        XCTAssertEqual(menu.items.map(\.id), ["slash:btw"])
        XCTAssertEqual(menu.activeID, "slash:btw")

        XCTAssertTrue(menu.handleKey(try key(kVK_Escape)))
        XCTAssertFalse(menu.isOpen)
        menu.update(text: "/bt", selection: NSRange(location: 3, length: 0))
        XCTAssertFalse(menu.isOpen, "Typing on in the word Escape closed keeps it closed.")

        menu.update(text: "/bt /", selection: NSRange(location: 5, length: 0))
        XCTAssertEqual(menu.items.map(\.id), ["slash:model"], "Side chats start only at the message start.")
        menu.update(text: "/bt /", selection: NSRange(location: 2, length: 0))
        XCTAssertFalse(menu.isOpen)
        menu.update(text: "/bt /", selection: NSRange(location: 5, length: 0))
        XCTAssertFalse(menu.isOpen, "Moving the caret back into a word does not reopen its menu.")
        XCTAssertFalse(menu.handleKey(try key(kVK_Escape)))

        menu.update(text: "/bt /m", selection: NSRange(location: 6, length: 0))
        XCTAssertTrue(menu.isOpen)
        menu.update(text: "/bt /m", selection: NSRange(location: 4, length: 2))
        XCTAssertFalse(menu.isOpen, "A selection is not a caret in a word.")
        menu.update(text: "/bt /mo", selection: NSRange(location: 7, length: 0))
        menu.reset(text: "Sent")
        XCTAssertFalse(menu.isOpen)
        XCTAssertEqual(menu.items, [])
    }

    func testAtMenuWithoutACheckoutFindsNothing() {
        let menu = ComposerCommandMenu()
        menu.update(text: "@", selection: NSRange(location: 1, length: 0))
        XCTAssertEqual(menu.trigger?.kind, .path)
        XCTAssertFalse(menu.isLoading)
        XCTAssertEqual(menu.items, [])
    }

    func testAtMenuListsFilesAndFoldersOfTheThreadCheckout() async throws {
        let fixture = try await Checkout()
        defer { fixture.remove() }
        let location = fixture.location
        let all = try await WorkspaceFileSearch.entries(at: location, matching: "")
        XCTAssertEqual(Set(all.map(\.path)),
                       ["Sources", "Sources/App", "Sources/App/main.swift", "Sources/App/View.swift", "README.md", ".gitignore"])
        XCTAssertEqual(all.filter(\.isDirectory).map(\.path), ["Sources", "Sources/App"])
        let app = try await WorkspaceFileSearch.entries(at: location, matching: "app")
        XCTAssertEqual(app.first, WorkspaceFileSearch.Entry(path: "Sources/App", isDirectory: true))
        XCTAssertEqual(Set(app.dropFirst().map(\.path)), ["Sources/App/main.swift", "Sources/App/View.swift"])
        let limited = try await WorkspaceFileSearch.entries(at: location, matching: "", limit: 2)
        XCTAssertEqual(limited.count, 2)

        let menu = ComposerCommandMenu()
        menu.context.location = location
        menu.update(text: "see @mai", selection: NSRange(location: 8, length: 0))
        XCTAssertTrue(menu.isLoading)
        try await settle(menu)
        let first = try XCTUnwrap(menu.items.first)
        XCTAssertEqual(first.kind, .path("Sources/App/main.swift", isDirectory: false))
        XCTAssertEqual(first.label, "main.swift")
        XCTAssertEqual(first.description, "Sources/App")

        // The next query keeps the last rows on screen while it searches.
        menu.update(text: "see @read", selection: NSRange(location: 9, length: 0))
        XCTAssertTrue(menu.isLoading)
        XCTAssertEqual(menu.items.first?.label, "main.swift")
        try await settle(menu)
        XCTAssertEqual(menu.items.map(\.label), ["README.md"])
        XCTAssertEqual(menu.items.first?.description, "")
    }

    func testAtWordRunsOnPastSpacesWhileAThreadTitleMatches() throws {
        let menu = ComposerCommandMenu()
        let thread = ComposerThreadMention(id: UUID(), projectID: UUID(), title: "cl switchで切り替えたのに反応しない",
                                           lastActive: nil)
        menu.context.threads = [thread, ComposerThreadMention(id: UUID(), projectID: UUID(), title: "Fix login", lastActive: nil)]
        func type(_ text: String) { menu.update(text: text, selection: NSRange(location: text.utf16.count, length: 0)) }

        type("see @cl")
        XCTAssertEqual(menu.items.map(\.label), [thread.title])
        type("see @cl switch")
        XCTAssertEqual(menu.trigger, ComposerTrigger(kind: .path, query: "cl switch", range: NSRange(location: 4, length: 10)))
        XCTAssertEqual(menu.items.map(\.label), [thread.title])
        // A full-width space too, and the words need not sit together in the title.
        type("see @cl switch　反応")
        XCTAssertEqual(menu.items.map(\.label), [thread.title])
        // Moving the caret back inside the phrase keeps it; before the `@` closes it.
        menu.update(text: "see @cl switch　反応", selection: NSRange(location: 9, length: 0))
        XCTAssertEqual(menu.trigger?.query, "cl s")
        menu.update(text: "see @cl switch　反応", selection: NSRange(location: 2, length: 0))
        XCTAssertFalse(menu.isOpen)

        // Once nothing matches the menu closes, and the phrase does not reopen it.
        type("see @cl switch")
        XCTAssertFalse(menu.isOpen, "A phrase runs on only from an open menu.")
        type("@cl")
        type("@cl switch x")
        XCTAssertFalse(menu.isOpen)
        type("@cl switch ")
        XCTAssertFalse(menu.isOpen)

        // A line break ends the phrase.
        type("@cl")
        type("@cl\nswitch")
        XCTAssertFalse(menu.isOpen)

        // Escape closes the phrase for good.
        type("@cl")
        type("@cl sw")
        XCTAssertTrue(menu.handleKey(try key(kVK_Escape)))
        type("@cl swi")
        XCTAssertFalse(menu.isOpen)

        // Without a thread to name, a space ends the word as before.
        type("@src")
        XCTAssertTrue(menu.isOpen)
        type("@src ")
        XCTAssertFalse(menu.isOpen)
    }

    func testAPhraseListsOnlyThreadsAndSearchesNoFiles() async throws {
        let fixture = try await Checkout()
        defer { fixture.remove() }
        let menu = ComposerCommandMenu()
        menu.context.location = fixture.location
        menu.context.threads = [ComposerThreadMention(id: UUID(), projectID: UUID(), title: "Read me first", lastActive: nil)]

        menu.update(text: "@read", selection: NSRange(location: 5, length: 0))
        try await settle(menu)
        XCTAssertEqual(menu.items.map(\.label), ["Read me first", "README.md"])
        menu.update(text: "@read me", selection: NSRange(location: 8, length: 0))
        XCTAssertFalse(menu.isLoading)
        XCTAssertEqual(menu.items.map(\.label), ["Read me first"])
    }

    func testChoosingRowsReplacesTheWordInTheFieldEditor() async throws {
        try requireTestDesktop()
        let fixture = try await Checkout()
        defer { fixture.remove() }
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 480, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let field = ComposerTextField.Field()
        field.cell = ComposerTextField.Cell(textCell: "")
        field.isEditable = true
        field.frame = NSRect(x: 0, y: 0, width: 480, height: 80)
        window.contentView?.addSubview(field)
        let menu = ComposerCommandMenu()
        var pickerOpened = 0
        var armed = 0
        menu.context = .init(location: fixture.location, sideChat: .init(available: true), canChooseModel: true,
                             openModelPicker: { pickerOpened += 1 },
                             piCommands: [PiCommand(name: "compact", source: .builtin),
                                          PiCommand(name: "skill:pdf", description: "Read PDFs", source: .skill)],
                             canClear: true, armFreshSession: { armed += 1 })
        field.commandMenu = menu
        menu.field = field
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? ComposerTextField.Editor)

        editor.insertText("/si", replacementRange: editor.selectedRange())
        XCTAssertEqual(menu.activeID, "slash:side")
        XCTAssertTrue(menu.handleKey(try key(kVK_Tab)))
        XCTAssertEqual(editor.string, "/side ")
        XCTAssertFalse(menu.isOpen)

        editor.string = ""
        editor.insertText("/mo", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(menu.handleKey(try key(kVK_Return)))
        XCTAssertEqual(editor.string, "")
        XCTAssertEqual(pickerOpened, 1)

        editor.insertText("/cle", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(menu.handleKey(try key(kVK_Return)))
        XCTAssertEqual(editor.string, "")
        XCTAssertEqual(armed, 1)

        editor.insertText("/comp", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertTrue(menu.handleKey(try key(kVK_Tab)))
        XCTAssertEqual(editor.string, "/compact ")
        editor.string = ""

        // A skill chosen from `$` (or `/`) goes in as T3 Code's `$name` chip, which Pi expands.
        editor.insertText("Summarize $pd", replacementRange: NSRange(location: 0, length: 0))
        XCTAssertEqual(menu.activeID, "skill:pdf")
        XCTAssertTrue(menu.handleKey(try key(kVK_Return)))
        XCTAssertEqual(editor.string, "Summarize $pdf ")
        editor.string = ""

        editor.insertText("Read @mai tonight", replacementRange: NSRange(location: 0, length: 0))
        editor.setSelectedRange(NSRange(location: 9, length: 0))
        // Moving the caret into the word opens nothing; typing in it does.
        XCTAssertFalse(menu.isOpen)
        editor.insertText("n", replacementRange: NSRange(location: 9, length: 0))
        try await settle(menu)
        XCTAssertEqual(menu.items.first?.label, "main.swift")
        XCTAssertTrue(menu.handleKey(try key(kVK_Return)))
        XCTAssertEqual(editor.string, "Read [main.swift](Sources/App/main.swift) tonight")
        XCTAssertFalse(menu.isOpen)
    }

    private func key(_ code: Int, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                       windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                       isARepeat: false, keyCode: UInt16(code)))
    }

    private func settle(_ menu: ComposerCommandMenu) async throws {
        for _ in 0..<250 where menu.isLoading {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(menu.isLoading, "The file search did not finish.")
    }

    /// An untracked checkout with an ignored build folder.
    private struct Checkout {
        let root: URL
        let location: WorkspaceFilesLocation

        init() async throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: root.appending(path: "Sources/App"), withIntermediateDirectories: true)
            do {
                _ = try await GitWorkspace(path: root.path).run(["init", "-qb", "main"])
                try FileManager.default.createDirectory(at: root.appending(path: "build"), withIntermediateDirectories: false)
                for (path, text) in [("Sources/App/main.swift", "print(1)\n"), ("Sources/App/View.swift", "struct V {}\n"),
                                     ("README.md", "# Fixture\n"), (".gitignore", "build/\n"), ("build/out.txt", "out\n")] {
                    try text.write(to: root.appending(path: path), atomically: true, encoding: .utf8)
                }
                let thread = Conversation(id: UUID(), title: "Menu", location: .worktree(path: root.path, base: nil),
                                          isDraft: true, composerText: "")
                let project = Project(id: UUID(), path: root.path, title: "Menu fixture", conversations: [thread],
                                      selectedConversation: thread.id)
                location = try XCTUnwrap(WorkspaceFilesLocation(thread: thread, project: project))
            } catch {
                try? FileManager.default.removeItem(at: root)
                throw error
            }
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}

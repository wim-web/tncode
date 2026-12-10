import AppKit
import Carbon
import XCTest
@testable import tncode

@MainActor
final class KeybindingsTests: XCTestCase {
    private func press(_ key: String, command: Bool = false, control: Bool = false, option: Bool = false,
                       shift: Bool = false) -> KeybindingEvent {
        KeybindingEvent(keys: [key], command: command, control: control, option: option, shift: shift)
    }

    // MARK: Parsing

    func testShortcutsParseAndPrintLikeT3Code() throws {
        let chord = try XCTUnwrap(KeybindingShortcut(parsing: " Mod + Shift + B "))
        XCTAssertEqual(chord, KeybindingShortcut(key: "b", shift: true, mod: true))
        XCTAssertEqual(chord.input, "mod+shift+b")
        XCTAssertEqual(chord.label, "⇧⌘B")
        XCTAssertEqual(chord.pillParts, ["⌘", "⇧", "B"])
        XCTAssertEqual(KeybindingShortcut(parsing: "mod++")?.key, "+")
        XCTAssertEqual(KeybindingShortcut(parsing: "cmd+shift+[")?.input, "meta+shift+[")
        XCTAssertEqual(KeybindingShortcut(parsing: "ctrl+alt+space")?.label, "⌃⌥Space")
        XCTAssertEqual(KeybindingShortcut(parsing: "esc")?.key, "escape")
        XCTAssertEqual(KeybindingShortcut(parsing: "mod+shift+arrowup")?.label, "⇧⌘Up")
        XCTAssertEqual(KeybindingShortcut(parsing: "mod+shift+arrowup")?.pillParts, ["⌘", "⇧", "arrowup"])
        XCTAssertNil(KeybindingShortcut(parsing: "mod+"))
        XCTAssertNil(KeybindingShortcut(parsing: "a+b"))
        XCTAssertNil(KeybindingShortcut(parsing: "mod+shift"))
        XCTAssertNil(KeybindingShortcut(parsing: ""))
        // ⌘ and meta press the same keys.
        XCTAssertEqual(KeybindingShortcut(parsing: "mod+k")?.conflictKey, KeybindingShortcut(parsing: "cmd+k")?.conflictKey)
    }

    func testWhenClausesParsePrintAndEvaluate() throws {
        let clause = try XCTUnwrap(KeybindingWhen(parsing: "rightPanelOpen&&!terminalFocus"))
        XCTAssertEqual(clause.expression, "rightPanelOpen && !terminalFocus")
        XCTAssertTrue(clause.evaluate(KeybindingContext(rightPanelOpen: true)))
        XCTAssertFalse(clause.evaluate(KeybindingContext(terminalFocus: true, rightPanelOpen: true)))
        XCTAssertEqual(KeybindingWhen(parsing: "(a || b) && !(c && d)")?.expression, "(a || b) && !(c && d)")
        XCTAssertEqual(KeybindingWhen(parsing: "!!a")?.expression, "!!a")
        XCTAssertNil(KeybindingWhen(parsing: "a &&"))
        XCTAssertNil(KeybindingWhen(parsing: "(a"))
        XCTAssertNil(KeybindingWhen(parsing: "a b"))
        XCTAssertNil(KeybindingWhen(parsing: "a & b"))
        XCTAssertNil(KeybindingWhen(parsing: "  "))
        XCTAssertTrue(KeybindingWhen(parsing: "isMac && isDesktop && !isWeb")!.evaluate(.init()))
        XCTAssertFalse(KeybindingWhen(parsing: "false || unknownThing")!.evaluate(.init()))
        XCTAssertEqual(Array(KeybindingWhen.knownVariables.prefix(7)),
                       ["terminalFocus", "terminalOpen", "previewOpen", "isWeb", "isDesktop", "true", "false"])
        XCTAssertTrue(KeybindingWhen.isKnown("modelPickerOpen"))
        XCTAssertFalse(KeybindingWhen.isKnown("editableFocus"))
    }

    // MARK: Matching

    func testDefaultsResolveTheSameChordByContext() {
        let config = KeybindingConfig.defaults
        XCTAssertEqual(config.command(for: press("b", command: true), in: .init()), .sidebarToggle)
        XCTAssertEqual(config.command(for: press("w", command: true), in: .init()), .rightPanelClose)
        XCTAssertEqual(config.command(for: press("w", command: true), in: .init(terminalFocus: true)), .terminalToggle)
        XCTAssertEqual(config.command(for: press("j", command: true), in: .init(terminalFocus: true)), .terminalToggle)
        XCTAssertEqual(config.command(for: press("n", command: true), in: .init()), .chatNew)
        XCTAssertEqual(config.command(for: press("n", command: true), in: .init(terminalFocus: true)), .terminalNew)
        XCTAssertEqual(config.command(for: press("[", command: true, shift: true), in: .init()), .threadPrevious)
        XCTAssertEqual(config.command(for: press("[", command: true, shift: true), in: .init(terminalFocus: true)),
                       .terminalPrevious)
        XCTAssertEqual(config.command(for: press("f", command: true), in: .init()), .chatFind)
        XCTAssertEqual(config.command(for: press("f", command: true), in: .init(previewFocus: true)), .previewFind)
        XCTAssertEqual(config.command(for: press("1", command: true), in: .init()), KeybindingCommand.threadJumps[0])
        XCTAssertEqual(config.command(for: press("9", command: true), in: .init(modelPickerOpen: true)),
                       KeybindingCommand.modelPickerJumps[8])
        XCTAssertEqual(config.command(for: press("t", command: true), in: .init()), nil)
        XCTAssertEqual(config.command(for: press("t", command: true), in: .init(rightPanelOpen: true)), .rightPanelNew)
        XCTAssertEqual(config.command(for: press("c"), in: .init(usagePageOpen: true)), .usageCost)
        XCTAssertNil(config.command(for: press("c"), in: .init()))
        XCTAssertEqual(config.command(for: press("2", command: true, shift: true), in: .init(usagePageOpen: true)),
                       .usagePeriodWeek)
        XCTAssertEqual(config.command(for: press("b", command: true, option: true), in: .init()), .rightPanelToggle)
        XCTAssertEqual(config.command(for: press("arrowdown", command: true, shift: true),
                                      in: .init(modelPickerOpen: true)), .modelPickerNextProvider)
        // ctrl+alt+[ only applies away from the Mac.
        XCTAssertNil(config.command(for: press("[", control: true, option: true), in: .init(terminalFocus: true)))
        // Extra modifiers do not match.
        XCTAssertNil(config.command(for: press("b", command: true, control: true), in: .init()))
    }

    func testOppositeSendTakesShiftWhenSendingNeedsAModifier() {
        let config = KeybindingConfig.defaults
        let running = KeybindingContext(composerFocus: true, turnRunning: true)
        XCTAssertEqual(config.command(for: press("enter", command: true), in: running), .composerSendAlternate)
        var needsModifier = running
        needsModifier.composerRequiresModifier = true
        XCTAssertNil(config.command(for: press("enter", command: true), in: needsModifier))
        XCTAssertEqual(config.command(for: press("enter", command: true, shift: true), in: needsModifier),
                       .composerSendAlternate)
        XCTAssertNil(config.command(for: press("enter", command: true), in: .init(composerFocus: true)))
        XCTAssertEqual(config.label(for: .composerSendAlternate, in: needsModifier), "⇧⌘Enter")
    }

    func testLabelsFollowTheEffectiveShortcut() {
        let config = KeybindingConfig.defaults
        XCTAssertEqual(config.label(for: .sidebarToggle), "⌘B")
        XCTAssertEqual(config.label(for: .chatNewWithoutProject), "⌥⌘N")
        XCTAssertNil(config.label(for: .terminalNew))
        XCTAssertEqual(config.label(for: .terminalNew, in: .init(terminalFocus: true)), "⌘N")
        XCTAssertEqual(config.label(for: .terminalPrevious, in: .init(terminalFocus: true)), "⇧⌘[")
        XCTAssertEqual(config.hint("Toggle main sidebar", for: .sidebarToggle), "Toggle main sidebar (⌘B)")
        XCTAssertEqual(config.shortcut(for: .commandPaletteToggle)?.keyboardShortcut,
                       .init("k", modifiers: .command))
        let unassigned = KeybindingConfig(custom: [ResolvedKeybinding(.init(key: "mod+b", command: "sidebar.toggle",
                                                                            when: "false"))!])
        XCTAssertNil(unassigned.label(for: .sidebarToggle))
        XCTAssertEqual(unassigned.hint("Toggle main sidebar", for: .sidebarToggle), "Toggle main sidebar")
    }

    func testRecordedChordsUseUnshiftedKeysAndT3Tokens() {
        XCTAssertEqual(press("b", command: true, shift: true).recorded, "mod+shift+b")
        XCTAssertEqual(press("1", command: true, option: true, shift: true).recorded, "mod+alt+shift+1")
        XCTAssertEqual(press(" ", control: true).recorded, "ctrl+space")
        XCTAssertEqual(press("escape", command: true).recorded, "mod+esc")
        XCTAssertEqual(press("f6").recorded, "f6")
        XCTAssertEqual(press("arrowup", command: true).recorded, "mod+arrowup")
        XCTAssertNil(KeybindingEvent(keys: [], command: true).recorded)
    }

    func testKeyEventsReadSpecialKeysAndLetters() throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0,
            context: nil, characters: "B", charactersIgnoringModifiers: "B", isARepeat: false, keyCode: UInt16(kVK_ANSI_B)))
        let read = KeybindingEvent(event)
        XCTAssertTrue(read.keys.contains("b"))
        XCTAssertTrue(read.command && read.shift && !read.option && !read.control)
        XCTAssertEqual(read.recorded, "mod+shift+b")
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
            keyCode: UInt16(kVK_Escape)))
        XCTAssertEqual(KeybindingEvent(escape).keys, ["escape"])
        XCTAssertEqual(KeybindingEvent(escape).recorded, "esc")
        let f6 = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.function], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\u{F709}", charactersIgnoringModifiers: "\u{F709}", isARepeat: false,
            keyCode: UInt16(kVK_F6)))
        XCTAssertEqual(KeybindingEvent(f6).recorded, "f6")
    }

    // MARK: keybindings.json

    func testSavingOneDefaultKeepsTheCommandsOtherDefaults() throws {
        var file = KeybindingsFile()
        let original = KeybindingRule(key: "mod+n", command: "chat.new", when: "!terminalFocus")
        try file.upsert(KeybindingRule(key: "mod+m", command: "chat.new", when: "!terminalFocus"), replacing: original)
        XCTAssertEqual(file.rules, [
            KeybindingRule(key: "mod+shift+o", command: "chat.new", when: "!terminalFocus"),
            KeybindingRule(key: "mod+m", command: "chat.new", when: "!terminalFocus")
        ])
        let config = KeybindingConfig(custom: file.bindings)
        XCTAssertEqual(config.command(for: press("m", command: true), in: .init()), .chatNew)
        XCTAssertEqual(config.command(for: press("o", command: true, shift: true), in: .init()), .chatNew)
        XCTAssertNil(config.command(for: press("n", command: true), in: .init()))
        // Other commands keep their defaults.
        XCTAssertEqual(config.command(for: press("n", command: true, shift: true), in: .init()), .chatNewLocal)
    }

    func testUnassignResetAndRemove() throws {
        var file = KeybindingsFile()
        let sidebar = KeybindingRule(key: "mod+b", command: "sidebar.toggle")
        try file.upsert(KeybindingRule(key: "mod+b", command: "sidebar.toggle", when: "false"), replacing: sidebar)
        var rows = KeybindingRow.rows(for: KeybindingConfig(custom: file.bindings))
        let unassigned = try XCTUnwrap(rows.first { $0.command == .sidebarToggle })
        XCTAssertTrue(unassigned.isUnassigned)
        XCTAssertEqual(unassigned.source, .custom)
        XCTAssertEqual(unassigned.defaultKey, "mod+b")
        XCTAssertEqual(unassigned.defaultWhen, "")
        XCTAssertNil(KeybindingConfig(custom: file.bindings).command(for: press("b", command: true), in: .init()))

        // Reset to default writes the default back in place of the unassigned rule.
        try file.upsert(KeybindingRule(key: "mod+b", command: "sidebar.toggle"), replacing: unassigned.rule)
        rows = KeybindingRow.rows(for: KeybindingConfig(custom: file.bindings))
        XCTAssertEqual(rows.first { $0.command == .sidebarToggle }?.source, .default)

        try file.upsert(KeybindingRule(key: "mod+shift+y", command: "terminal.toggle"), replacing: nil)
        rows = KeybindingRow.rows(for: KeybindingConfig(custom: file.bindings))
        // Adding a key keeps both defaults: ⌘J everywhere and ⌘W in a terminal.
        XCTAssertEqual(rows.filter { $0.command == .terminalToggle }.map(\.key).sorted(), ["mod+j", "mod+shift+y", "mod+w"])
        let added = try XCTUnwrap(rows.first { $0.key == "mod+shift+y" })
        XCTAssertEqual(added.source, .custom)
        file.remove(added.rule)
        XCTAssertFalse(KeybindingRow.rows(for: KeybindingConfig(custom: file.bindings)).contains { $0.key == "mod+shift+y" })
    }

    func testFileKeepsEntriesTncodeCannotReadAndWritesT3Order() throws {
        let data = Data("""
        [
          {"command": "composer.dictation", "key": "mod+shift+d"},
          {"key": "mod+b", "command": "sidebar.toggle"},
          {"key": "mod+", "command": "sidebar.toggle"},
          42
        ]
        """.utf8)
        var file = try KeybindingsFile(data: data)
        XCTAssertEqual(file.rules, [KeybindingRule(key: "mod+b", command: "sidebar.toggle")])
        try file.upsert(KeybindingRule(key: "mod+e", command: "sidebar.toggle"),
                        replacing: KeybindingRule(key: "mod+b", command: "sidebar.toggle"))
        let text = String(decoding: file.encoded(), as: UTF8.self)
        XCTAssertTrue(text.contains("\"command\" : \"composer.dictation\""), text)
        XCTAssertTrue(text.contains("  {\n    \"key\": \"mod+e\",\n    \"command\": \"sidebar.toggle\"\n  }"), text)
        XCTAssertTrue(text.contains("  42"), text)
        let reread = try KeybindingsFile(data: file.encoded())
        XCTAssertEqual(reread.entries.count, 4)
        XCTAssertEqual(reread.rules, [KeybindingRule(key: "mod+e", command: "sidebar.toggle")])
        XCTAssertThrowsError(try KeybindingsFile(data: Data("{}".utf8)))
    }

    func testRulesMatchAcrossSpellings() {
        XCTAssertTrue(KeybindingRule(key: "Mod+Shift+B", command: "threadPanel.toggle", when: "!terminalFocus")
            .isSame(as: KeybindingRule(key: "mod+shift+b", command: "threadPanel.toggle", when: "! terminalFocus")))
        XCTAssertFalse(KeybindingRule(key: "mod+b", command: "sidebar.toggle")
            .isSame(as: KeybindingRule(key: "mod+b", command: "sidebar.toggle", when: "true")))
    }

    // MARK: Rows

    func testRowsGroupSortAndFlagConflicts() throws {
        let rows = KeybindingRow.rows(for: .defaults)
        XCTAssertEqual(rows.count, Set(rows.map(\.id)).count)
        XCTAssertTrue(rows.allSatisfy { $0.source == .default && !$0.isUnassigned })
        let groups = KeybindingGroup.groups(for: rows)
        XCTAssertEqual(groups.map(\.id), ["navigation", "threads", "composer", "terminal", "preview", "other"])
        XCTAssertEqual(groups.first?.rows.first?.command, .commandPaletteToggle)
        let other = try XCTUnwrap(groups.last)
        XCTAssertEqual(other.rows.prefix(2).map(\.command), [.navigationBack, .navigationForward])
        XCTAssertEqual(other.rows.filter { $0.command.rawValue.hasPrefix("usage.") }.map(\.command),
                       [.usageOpen, .usageCost, .usageTokens, .usageLimits, .usagePeriodDay, .usagePeriodWeek,
                        .usagePeriodMonth, .usagePeriodQuarter])
        // thread.previous has no condition, so it overlaps terminal.previous on ⇧⌘[ as in T3 Code.
        let previous = try XCTUnwrap(rows.first { $0.command == .threadPrevious })
        XCTAssertEqual(previous.conflicts, ["Terminal: Previous"])
        XCTAssertTrue(try XCTUnwrap(rows.first { $0.command == .sidebarToggle }).conflicts.isEmpty)
        XCTAssertEqual(KeybindingRow.conflicts(in: rows, rowID: "new", key: "mod+b", when: ""), ["Sidebar: Toggle"])
        XCTAssertEqual(KeybindingRow.conflicts(in: rows, rowID: "new", key: "mod+b", when: "false"), [])
        XCTAssertEqual(rows.first { $0.command == .chatNew }?.previewLabels.isEmpty, false)
        XCTAssertEqual(KeybindingRow.filter(rows, query: "⌘").count, 0)
        XCTAssertEqual(KeybindingRow.filter(rows, query: "mod+shift+b").map(\.command), [.threadPanelToggle])
        XCTAssertEqual(KeybindingRow.filter(rows, query: "sidebar: toggle").map(\.command), [.sidebarToggle])
        XCTAssertTrue(KeybindingRow.filter(rows, query: "previewfocus").contains { $0.command == .previewFind })
        let options = KeybindingCommand.options(for: .defaults)
        XCTAssertEqual(Set(options), KeybindingCommand.supported)
    }

    // MARK: Settings search and handlers

    func testSettingsSearchFindsThePageAndEachCommandsRow() {
        let availability = SettingsSearchAvailability(hasProjectScope: false, usesCustomSearch: false)
        var search = SettingsSearch()
        search.query = "keybindings"
        XCTAssertEqual(search.results(available: availability).first?.page, .keybindings)
        XCTAssertNil(search.results(available: availability).first?.keybinding)
        search.query = "PR monitoring"
        XCTAssertEqual(search.results(available: availability).first?.anchor, .watchNewPullRequestLinks)
        search.query = "sidebar: toggle"
        let toggle = search.results(available: availability).first
        XCTAssertEqual(toggle?.keybinding, .sidebarToggle)
        XCTAssertEqual(toggle?.id, "keybinding-sidebar.toggle")
        search.query = "mod+shift+b"
        XCTAssertEqual(search.results(available: availability).first?.keybinding, .threadPanelToggle)
        // Rows of commands come after the settings themselves.
        search.query = "terminal"
        let results = search.results(available: availability)
        let firstRow = results.firstIndex { $0.keybinding != nil } ?? results.count
        XCTAssertTrue(results[..<firstRow].allSatisfy { !$0.secondary })
        XCTAssertTrue(results[firstRow...].allSatisfy(\.secondary))
        let all = SettingsSearch.availableResults(availability)
        XCTAssertEqual(all.count, Set(all.map(\.id)).count)
        XCTAssertEqual(SettingsDeepLink(url: URL(string: "tncode://settings/keybindings")!)?.page, .keybindings)
    }

    func testHandlersFollowARemappedKey() throws {
        var file = KeybindingsFile()
        try file.upsert(KeybindingRule(key: "mod+e", command: "commandPalette.toggle", when: "!terminalFocus"),
                        replacing: KeybindingRule(key: "mod+k", command: "commandPalette.toggle", when: "!terminalFocus"))
        try file.upsert(KeybindingRule(key: "mod+alt+[", command: "thread.previous"),
                        replacing: KeybindingRule(key: "mod+shift+[", command: "thread.previous"))
        let config = KeybindingConfig(custom: file.bindings)
        func key(_ characters: String, _ code: Int, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                           windowNumber: 0, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false,
                                           keyCode: UInt16(code)))
        }
        XCTAssertEqual(CommandPaletteSession.Key(try key("e", kVK_ANSI_E, .command), keybindings: config), .toggle(nil))
        XCTAssertNil(CommandPaletteSession.Key(try key("k", kVK_ANSI_K, .command), keybindings: config))
        XCTAssertEqual(CommandPaletteSession.Key(try key("k", kVK_ANSI_K, .command)), .toggle(nil))
        XCTAssertEqual(CommandPaletteSession.Key(try key("3", kVK_ANSI_3, .command), keybindings: config), .projectNumber(3))
        XCTAssertEqual(CommandPaletteSession.Key.toggle(nil).shortcutLabel(in: config), "⌘E")
        XCTAssertEqual(SidebarThreadShortcut(config.command(for: press("[", command: true, option: true), in: .init())),
                       .previous)
        XCTAssertNil(SidebarThreadShortcut(config.command(for: press("[", command: true, shift: true), in: .init())))
        XCTAssertEqual(SidebarThreadShortcut(KeybindingCommand.threadJumps[4]), .number(4))
        XCTAssertNil(ThreadTerminal.Command.close.shortcut(in: .defaults))
        XCTAssertEqual(ThreadTerminal.Command.new.shortcut(in: .defaults), "⌘N")
    }

    // MARK: Store

    func testStoreSavesReloadsAndWritesDefaultsForTheEditor() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "keybindings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = KeybindingStore(root: root)
        XCTAssertEqual(store.config, .defaults)
        try store.save(KeybindingRule(key: "mod+e", command: "sidebar.toggle"),
                       replacing: KeybindingRule(key: "mod+b", command: "sidebar.toggle"))
        XCTAssertEqual(store.config.label(for: .sidebarToggle), "⌘E")
        XCTAssertEqual(KeybindingStore(root: root).config, store.config)
        try Data("not json".utf8).write(to: store.fileURL)
        store.reload()
        XCTAssertEqual(store.config, .defaults)
        XCTAssertEqual(store.loadFailure, "expected JSON array")
        XCTAssertThrowsError(try store.save(KeybindingRule(key: "mod+e", command: "sidebar.toggle"), replacing: nil))
        try FileManager.default.removeItem(at: store.fileURL)
        let url = try store.editableFileURL()
        XCTAssertEqual(try KeybindingsFile(data: Data(contentsOf: url)).rules, KeybindingCommand.defaultRules)
        XCTAssertNil(store.loadFailure)
        XCTAssertEqual(store.config.bindings, KeybindingConfig.defaults.bindings)
    }
}

import AppKit
import Carbon
import Combine
import Foundation
import SwiftUI

// T3 Code's keybindings for the commands tncode has: packages/shared/src/keybindings.ts (rules, parsing, defaults),
// apps/web/src/keybindings.ts (matching), apps/server/src/keybindings.ts (keybindings.json) and
// components/settings/KeybindingsSettings.logic.ts (the settings rows).

// MARK: Shortcut

/// A key chord as keybindings.json spells it, such as "mod+shift+b". `mod` is ⌘ on the Mac.
struct KeybindingShortcut: Hashable {
    /// Lowercased key: a character, " " for Space, "escape", "enter", "arrowup", "f6"…
    var key: String
    var meta = false
    var ctrl = false
    var shift = false
    var alt = false
    var mod = false

    init(key: String, meta: Bool = false, ctrl: Bool = false, shift: Bool = false, alt: Bool = false, mod: Bool = false) {
        self.key = key
        self.meta = meta
        self.ctrl = ctrl
        self.shift = shift
        self.alt = alt
        self.mod = mod
    }

    /// T3 Code's parseKeybindingShortcut. "mod++" is ⌘ and the + key.
    init?(parsing value: String) {
        var tokens = value.lowercased().split(separator: "+", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var trailingEmpty = 0
        while tokens.last == "" {
            trailingEmpty += 1
            tokens.removeLast()
        }
        if trailingEmpty == 2 {
            tokens.append("+")
        } else if trailingEmpty != 0 {
            return nil
        }
        guard !tokens.isEmpty, !tokens.contains(where: \.isEmpty) else { return nil }
        var key: String?
        for token in tokens {
            switch token {
            case "cmd", "meta": meta = true
            case "ctrl", "control": ctrl = true
            case "shift": shift = true
            case "alt", "option": alt = true
            case "mod": mod = true
            default:
                guard key == nil else { return nil }
                key = token == "space" ? " " : token == "esc" ? "escape" : token
            }
        }
        guard let key else { return nil }
        self.key = key
    }

    /// keybindings.json tokens in T3 Code's order: mod, meta, ctrl, alt, shift, then the key.
    var parts: [String] {
        var parts: [String] = []
        if mod { parts.append("mod") }
        if meta { parts.append("meta") }
        if ctrl { parts.append("ctrl") }
        if alt { parts.append("alt") }
        if shift { parts.append("shift") }
        parts.append(key == " " ? "space" : key == "escape" ? "esc" : key)
        return parts
    }

    /// The spelling Settings writes, such as "mod+shift+b".
    var input: String { parts.joined(separator: "+") }

    /// Chords that press the same keys share this; on the Mac `mod` and `meta` are both ⌘.
    var conflictKey: String {
        [key, meta || mod ? "meta" : "", ctrl ? "ctrl" : "", shift ? "shift" : "", alt ? "alt" : ""]
            .joined(separator: "|")
    }

    /// T3 Code's formatShortcutLabel on the Mac: "⇧⌘B".
    var label: String {
        (ctrl ? "⌃" : "") + (alt ? "⌥" : "") + (shift ? "⇧" : "") + (meta || mod ? "⌘" : "") + Self.keyLabel(key)
    }

    static func keyLabel(_ key: String) -> String {
        switch key {
        case " ": return "Space"
        case "escape": return "Esc"
        case "arrowup": return "Up"
        case "arrowdown": return "Down"
        case "arrowleft": return "Left"
        case "arrowright": return "Right"
        case "pageup": return "PageUp"
        case "pagedown": return "PageDown"
        default:
            if key.count == 1 { return key.uppercased() }
            return key.prefix(1).uppercased() + key.dropFirst()
        }
    }

    /// The chips Settings shows for this chord (KeybindingPill): modifier glyphs, then the key.
    var pillParts: [String] {
        var parts = self.parts
        let key = parts.removeLast()
        let modifiers = parts.map { part -> String in
            switch part {
            case "mod", "meta": "⌘"
            case "shift": "⇧"
            case "alt": "⌥"
            case "ctrl": "⌃"
            default: part
            }
        }
        return modifiers + [key.count == 1 ? key.uppercased() : key]
    }

    func matches(_ event: KeybindingEvent) -> Bool {
        event.command == (meta || mod) && event.control == ctrl && event.shift == shift && event.option == alt
            && event.keys.contains(key)
    }

    /// SwiftUI's menu shortcut for this chord, when it has one.
    var keyboardShortcut: KeyboardShortcut? {
        let equivalent: KeyEquivalent
        switch key {
        case "enter": equivalent = .return
        case "escape": equivalent = .escape
        case "tab": equivalent = .tab
        case " ": equivalent = .space
        case "backspace": equivalent = .delete
        case "delete": equivalent = .deleteForward
        case "arrowup": equivalent = .upArrow
        case "arrowdown": equivalent = .downArrow
        case "arrowleft": equivalent = .leftArrow
        case "arrowright": equivalent = .rightArrow
        case "home": equivalent = .home
        case "end": equivalent = .end
        case "pageup": equivalent = .pageUp
        case "pagedown": equivalent = .pageDown
        default:
            guard key.count == 1, let character = key.first else { return nil }
            equivalent = KeyEquivalent(character)
        }
        var modifiers: SwiftUI.EventModifiers = []
        if meta || mod { modifiers.insert(.command) }
        if ctrl { modifiers.insert(.control) }
        if alt { modifiers.insert(.option) }
        if shift { modifiers.insert(.shift) }
        return KeyboardShortcut(equivalent, modifiers: modifiers)
    }
}

// MARK: When clauses

/// A parsed `when` clause: variables joined with !, &&, || and parentheses.
indirect enum KeybindingWhen: Hashable {
    case identifier(String)
    case not(KeybindingWhen)
    case and(KeybindingWhen, KeybindingWhen)
    case or(KeybindingWhen, KeybindingWhen)

    static let maxDepth = 64

    private enum Token: Equatable { case identifier(String), not, and, or, open, close }

    /// T3 Code's parseKeybindingWhenExpression.
    init?(parsing expression: String) {
        guard let tokens = Self.tokens(in: expression), !tokens.isEmpty else { return nil }
        var parser = Parser(tokens: tokens)
        guard let node = parser.parseOr(depth: 0), parser.index == tokens.count else { return nil }
        self = node
    }

    private static func tokens(in expression: String) -> [Token]? {
        var tokens: [Token] = []
        let characters = Array(expression)
        var index = 0
        while index < characters.count {
            let current = characters[index]
            if current.isWhitespace {
                index += 1
            } else if current == "&", index + 1 < characters.count, characters[index + 1] == "&" {
                tokens.append(.and)
                index += 2
            } else if current == "|", index + 1 < characters.count, characters[index + 1] == "|" {
                tokens.append(.or)
                index += 2
            } else if current == "!" {
                tokens.append(.not)
                index += 1
            } else if current == "(" {
                tokens.append(.open)
                index += 1
            } else if current == ")" {
                tokens.append(.close)
                index += 1
            } else if current.isASCII, current.isLetter || current == "_" {
                var end = index + 1
                while end < characters.count, characters[end].isASCII,
                      characters[end].isLetter || characters[end].isNumber || "_.-".contains(characters[end]) {
                    end += 1
                }
                tokens.append(.identifier(String(characters[index..<end])))
                index = end
            } else {
                return nil
            }
        }
        return tokens
    }

    private struct Parser {
        let tokens: [Token]
        var index = 0

        mutating func parsePrimary(depth: Int) -> KeybindingWhen? {
            guard depth <= KeybindingWhen.maxDepth, index < tokens.count else { return nil }
            switch tokens[index] {
            case .identifier(let name):
                index += 1
                return .identifier(name)
            case .open:
                index += 1
                guard let node = parseOr(depth: depth + 1), index < tokens.count, tokens[index] == .close else { return nil }
                index += 1
                return node
            default:
                return nil
            }
        }

        mutating func parseUnary(depth: Int) -> KeybindingWhen? {
            var notCount = 0
            while index < tokens.count, tokens[index] == .not {
                index += 1
                notCount += 1
                if notCount > KeybindingWhen.maxDepth { return nil }
            }
            guard var node = parsePrimary(depth: depth) else { return nil }
            for _ in 0..<notCount { node = .not(node) }
            return node
        }

        mutating func parseAnd(depth: Int) -> KeybindingWhen? {
            guard var left = parseUnary(depth: depth) else { return nil }
            while index < tokens.count, tokens[index] == .and {
                index += 1
                guard let right = parseUnary(depth: depth) else { return nil }
                left = .and(left, right)
            }
            return left
        }

        mutating func parseOr(depth: Int) -> KeybindingWhen? {
            guard var left = parseAnd(depth: depth) else { return nil }
            while index < tokens.count, tokens[index] == .or {
                index += 1
                guard let right = parseAnd(depth: depth) else { return nil }
                left = .or(left, right)
            }
            return left
        }
    }

    /// T3 Code's whenAstToExpression: "a && (b || !c)".
    var expression: String {
        switch self {
        case .identifier(let name): name
        case .not(let node): "!\(node.wrapped)"
        case .and(let left, let right): "\(left.wrapped) && \(right.wrapped)"
        case .or(let left, let right): "\(left.wrapped) || \(right.wrapped)"
        }
    }

    private var wrapped: String {
        switch self {
        case .identifier, .not: expression
        default: "(\(expression))"
        }
    }

    func evaluate(_ context: KeybindingContext) -> Bool {
        switch self {
        case .identifier(let name): context.value(of: name)
        case .not(let node): !node.evaluate(context)
        case .and(let left, let right): left.evaluate(context) && right.evaluate(context)
        case .or(let left, let right): left.evaluate(context) || right.evaluate(context)
        }
    }

    var identifiers: Set<String> {
        switch self {
        case .identifier(let name): [name]
        case .not(let node): node.identifiers
        case .and(let left, let right), .or(let left, let right): left.identifiers.union(right.identifiers)
        }
    }

    /// Variables Settings offers: T3 Code's core variables first, then the ones tncode's defaults use.
    static let knownVariables: [String] = {
        let core = ["terminalFocus", "terminalOpen", "previewOpen", "isWeb", "isDesktop", "true", "false"]
        let used = KeybindingCommand.defaultRules.compactMap(\.when).compactMap(KeybindingWhen.init(parsing:))
            .reduce(into: Set<String>()) { $0.formUnion($1.identifiers) }
        return core + used.subtracting(core).sorted()
    }()

    /// The variable a new condition starts with.
    static let defaultVariable = "terminalFocus"

    static func isKnown(_ variable: String) -> Bool { knownVariables.contains(variable) }
}

/// What is true where a key was pressed, for `when` clauses.
struct KeybindingContext: Equatable {
    var terminalFocus = false
    var terminalOpen = false
    var previewFocus = false
    var previewOpen = false
    var composerFocus = false
    var turnRunning = false
    var rightPanelOpen = false
    var modelPickerOpen = false
    var usagePageOpen = false
    /// The send setting needs a modifier for the composer's text: ⌘ Enter becomes ⇧⌘ Enter for the opposite action.
    var composerRequiresModifier = false

    func value(of variable: String) -> Bool {
        switch variable {
        case "true", "isMac", "isDesktop": true
        case "terminalFocus": terminalFocus
        case "terminalOpen": terminalOpen
        case "previewFocus": previewFocus
        case "previewOpen": previewOpen
        case "composerFocus": composerFocus
        case "turnRunning": turnRunning
        case "rightPanelOpen": rightPanelOpen
        case "modelPickerOpen": modelPickerOpen
        case "usagePageOpen": usagePageOpen
        default: false
        }
    }
}

// MARK: Commands

/// A command a keybinding runs, named as in T3 Code ("sidebar.toggle").
struct KeybindingCommand: RawRepresentable, Hashable, Comparable {
    let rawValue: String

    init(rawValue: String) { self.rawValue = rawValue }
    init(_ rawValue: String) { self.rawValue = rawValue }

    static func < (left: Self, right: Self) -> Bool { left.rawValue < right.rawValue }

    static let sidebarToggle = Self("sidebar.toggle")
    static let navigationBack = Self("navigation.back")
    static let navigationForward = Self("navigation.forward")
    static let terminalToggle = Self("terminal.toggle")
    static let rightPanelToggle = Self("rightPanel.toggle")
    static let threadPanelToggle = Self("threadPanel.toggle")
    static let rightPanelNew = Self("rightPanel.new")
    static let rightPanelClose = Self("rightPanel.close")
    static let pullRequestCopyNumber = Self("pullRequest.copyNumber")
    static let threadCopyReference = Self("thread.copyReference")
    static let terminalSplit = Self("terminal.split")
    static let terminalSplitVertical = Self("terminal.splitVertical")
    static let terminalNew = Self("terminal.new")
    static let terminalPrevious = Self("terminal.previous")
    static let terminalNext = Self("terminal.next")
    static let diffToggle = Self("diff.toggle")
    static let previewFind = Self("preview.find")
    static let commandPaletteToggle = Self("commandPalette.toggle")
    static let filePickerToggle = Self("filePicker.toggle")
    static let projectSearchToggle = Self("projectSearch.toggle")
    static let usageOpen = Self("usage.open")
    static let composerStash = Self("composer.stash")
    static let composerSendAlternate = Self("composer.sendAlternate")
    static let chatNew = Self("chat.new")
    static let chatNewLocal = Self("chat.newLocal")
    static let chatNewWithoutProject = Self("chat.newWithoutProject")
    static let chatFind = Self("chat.find")
    static let composerWorkspace = Self("composer.workspace")
    static let composerBranch = Self("composer.branch")
    static let modelPickerPreviousProvider = Self("modelPicker.previousProvider")
    static let modelPickerNextProvider = Self("modelPicker.nextProvider")
    static let threadPrevious = Self("thread.previous")
    static let threadNext = Self("thread.next")
    static let threadPin = Self("thread.pin")
    static let usageCost = Self("usage.cost")
    static let usageTokens = Self("usage.tokens")
    static let usageLimits = Self("usage.limits")
    static let usagePeriodDay = Self("usage.period.day")
    static let usagePeriodWeek = Self("usage.period.week")
    static let usagePeriodMonth = Self("usage.period.month")
    static let usagePeriodQuarter = Self("usage.period.quarter")

    /// ⌘1 to ⌘9: the nth sidebar thread, or the nth project in the command palette.
    static let threadJumps = (1...9).map { Self("thread.jump.\($0)") }
    /// ⌘1 to ⌘9 while the model picker is open: the nth model.
    static let modelPickerJumps = (1...9).map { Self("modelPicker.jump.\($0)") }

    /// 0-based position of a thread or model picker jump.
    var jumpIndex: Int? {
        for prefix in ["thread.jump.", "modelPicker.jump."] where rawValue.hasPrefix(prefix) {
            if let number = Int(rawValue.dropFirst(prefix.count)), (1...9).contains(number) { return number - 1 }
        }
        return nil
    }

    var isThreadJump: Bool { rawValue.hasPrefix("thread.jump.") && jumpIndex != nil }
    var isModelPickerJump: Bool { rawValue.hasPrefix("modelPicker.jump.") && jumpIndex != nil }

    /// Commands tncode runs. Rules for other T3 Code commands stay in keybindings.json but do nothing here.
    static let supported: Set<KeybindingCommand> = Set(defaultRules.map { Self($0.command) })

    var isSupported: Bool { Self.supported.contains(self) }

    /// T3 Code's DEFAULT_KEYBINDINGS for the commands tncode has, in its order: later rules win. One change: ⌘W in a
    /// terminal hides it like ⌘J instead of running T3's terminal.close, so the terminal opens and closes with one
    /// command. Its × and trash buttons still end the shell.
    static let defaultRules: [KeybindingRule] = {
        var rules: [KeybindingRule] = [
            .init(key: "mod+b", command: "sidebar.toggle"),
            .init(key: "mod+[", command: "navigation.back", when: "!terminalFocus"),
            .init(key: "mod+]", command: "navigation.forward", when: "!terminalFocus"),
            .init(key: "mod+j", command: "terminal.toggle"),
            .init(key: "mod+alt+b", command: "rightPanel.toggle"),
            .init(key: "mod+shift+b", command: "threadPanel.toggle", when: "!terminalFocus"),
            .init(key: "mod+t", command: "rightPanel.new", when: "rightPanelOpen && !terminalFocus"),
            .init(key: "mod+d", command: "terminal.split", when: "terminalFocus"),
            .init(key: "mod+shift+d", command: "terminal.splitVertical", when: "terminalFocus"),
            .init(key: "mod+n", command: "terminal.new", when: "terminalFocus"),
            .init(key: "mod+w", command: "terminal.toggle", when: "terminalFocus"),
            .init(key: "ctrl+alt+[", command: "terminal.previous", when: "terminalFocus && !isMac"),
            .init(key: "ctrl+alt+]", command: "terminal.next", when: "terminalFocus && !isMac"),
            .init(key: "mod+w", command: "rightPanel.close", when: "!terminalFocus"),
            .init(key: "mod+shift+k", command: "pullRequest.copyNumber", when: "!terminalFocus"),
            .init(key: "mod+shift+c", command: "thread.copyReference", when: "!terminalFocus"),
            .init(key: "mod+d", command: "diff.toggle", when: "!terminalFocus"),
            .init(key: "mod+f", command: "preview.find", when: "previewFocus"),
            .init(key: "mod+k", command: "commandPalette.toggle", when: "!terminalFocus"),
            .init(key: "mod+p", command: "filePicker.toggle", when: "!terminalFocus"),
            .init(key: "mod+shift+f", command: "projectSearch.toggle", when: "!terminalFocus"),
            .init(key: "mod+u", command: "usage.open", when: "!terminalFocus"),
            .init(key: "mod+s", command: "composer.stash", when: "!terminalFocus"),
            .init(key: "mod+enter", command: "composer.sendAlternate", when: "composerFocus && turnRunning"),
            .init(key: "mod+n", command: "chat.new", when: "!terminalFocus"),
            .init(key: "mod+shift+o", command: "chat.new", when: "!terminalFocus"),
            .init(key: "mod+shift+n", command: "chat.newLocal", when: "!terminalFocus"),
            .init(key: "mod+alt+n", command: "chat.newWithoutProject", when: "!terminalFocus"),
            .init(key: "mod+f", command: "chat.find", when: "!terminalFocus && !previewFocus"),
            .init(key: "mod+shift+x", command: "composer.workspace", when: "!terminalFocus"),
            .init(key: "mod+shift+g", command: "composer.branch", when: "!terminalFocus"),
            .init(key: "mod+shift+arrowup", command: "modelPicker.previousProvider", when: "modelPickerOpen"),
            .init(key: "mod+shift+arrowdown", command: "modelPicker.nextProvider", when: "modelPickerOpen"),
            .init(key: "mod+shift+[", command: "thread.previous"),
            .init(key: "mod+shift+]", command: "thread.next"),
            .init(key: "cmd+shift+[", command: "terminal.previous", when: "terminalFocus && isMac"),
            .init(key: "cmd+shift+]", command: "terminal.next", when: "terminalFocus && isMac"),
            .init(key: "mod+shift+p", command: "thread.pin", when: "!terminalFocus")
        ]
        rules += threadJumps.enumerated().map {
            .init(key: "mod+\($0.offset + 1)", command: $0.element.rawValue, when: "!modelPickerOpen && isDesktop")
        }
        rules += modelPickerJumps.enumerated().map {
            .init(key: "mod+\($0.offset + 1)", command: $0.element.rawValue, when: "modelPickerOpen && isDesktop")
        }
        rules += [
            .init(key: "c", command: "usage.cost", when: "usagePageOpen"),
            .init(key: "t", command: "usage.tokens", when: "usagePageOpen"),
            .init(key: "l", command: "usage.limits", when: "usagePageOpen"),
            .init(key: "mod+shift+1", command: "usage.period.day", when: "usagePageOpen"),
            .init(key: "mod+shift+2", command: "usage.period.week", when: "usagePageOpen"),
            .init(key: "mod+shift+3", command: "usage.period.month", when: "usagePageOpen"),
            .init(key: "mod+shift+4", command: "usage.period.quarter", when: "usagePageOpen")
        ]
        return rules
    }()

    static let defaultBindings: [ResolvedKeybinding] = defaultRules.compactMap(ResolvedKeybinding.init)

    /// T3 Code's command labels, in English (the localization keys).
    var englishTitle: String {
        if let title = Self.titles[rawValue] { return title }
        if let index = jumpIndex {
            return rawValue.hasPrefix("thread.") ? "Thread: Jump: \(index + 1)" : "Model Picker: Jump: \(index + 1)"
        }
        return rawValue.split(separator: ".").map { Self.titleCase(String($0)) }.joined(separator: ": ")
    }

    /// The label in the app's language.
    var title: String { NSLocalizedString(englishTitle, comment: "Keybinding command") }

    private static let titles: [String: String] = [
        "sidebar.toggle": "Sidebar: Toggle",
        "navigation.back": "Navigation: Back",
        "navigation.forward": "Navigation: Forward",
        "terminal.toggle": "Terminal: Toggle",
        "terminal.split": "Terminal: Split",
        "terminal.splitVertical": "Terminal: Split Vertical",
        "terminal.new": "Terminal: New",
        "terminal.previous": "Terminal: Previous",
        "terminal.next": "Terminal: Next",
        "rightPanel.toggle": "Right Panel: Toggle",
        "rightPanel.new": "Right Panel: New",
        "threadPanel.toggle": "Thread Panel: Toggle",
        "rightPanel.close": "Right Panel: Close",
        "pullRequest.copyNumber": "Pull request: Copy number",
        "thread.copyReference": "Copy thread or pull request link",
        "diff.toggle": "Diff: Toggle",
        "preview.find": "Preview: Find on Page",
        "commandPalette.toggle": "Command Palette: Toggle",
        "filePicker.toggle": "File Picker: Toggle",
        "projectSearch.toggle": "Project Search: Toggle",
        "usage.open": "Usage: Toggle",
        "composer.stash": "Composer: Stash",
        "composer.sendAlternate": "Composer: Opposite Queue or Steer Action",
        "chat.new": "Chat: New",
        "chat.newLocal": "Chat: New Local",
        "chat.newWithoutProject": "Chat: New Without Project",
        "chat.find": "Chat: Find",
        "composer.workspace": "Composer: Workspace",
        "composer.branch": "Composer: Branch",
        "modelPicker.previousProvider": "Model Picker: Previous Provider",
        "modelPicker.nextProvider": "Model Picker: Next Provider",
        "thread.previous": "Thread: Previous",
        "thread.next": "Thread: Next",
        "thread.pin": "Thread: Pin",
        "usage.cost": "Usage: Cost",
        "usage.tokens": "Usage: Tokens",
        "usage.limits": "Usage: Limits",
        "usage.period.day": "Usage: Period: Past 24h",
        "usage.period.week": "Usage: Period: 7 days",
        "usage.period.month": "Usage: Period: 30 days",
        "usage.period.quarter": "Usage: Period: 90 days"
    ]

    private static func titleCase(_ segment: String) -> String {
        var spaced = ""
        var previous: Character?
        for character in segment {
            if let previous, previous.isLowercase || previous.isNumber, character.isUppercase { spaced.append(" ") }
            spaced.append(character)
            previous = character
        }
        return spaced.split(whereSeparator: { "-_ ".contains($0) })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// Usage commands keep the order of the Usage page instead of the alphabet.
    private static let usageOrder: [KeybindingCommand: Int] = Dictionary(uniqueKeysWithValues: [
        usageOpen, usageCost, usageTokens, usageLimits, usagePeriodDay, usagePeriodWeek, usagePeriodMonth,
        usagePeriodQuarter
    ].enumerated().map { ($1, $0) })

    /// T3 Code's compareCommands: usage commands by rank, others by `key`.
    static func ordered(_ left: Self, _ right: Self, by key: (Self) -> String) -> Bool {
        let leftRank = usageOrder[left]
        let rightRank = usageOrder[right]
        if let leftRank, let rightRank { return leftRank < rightRank }
        let leftKey = key(leftRank == nil ? left : usageCost)
        let rightKey = key(rightRank == nil ? right : usageCost)
        return leftKey.localizedStandardCompare(rightKey) == .orderedAscending
    }
}

// MARK: Rules

/// One entry of keybindings.json.
struct KeybindingRule: Hashable {
    var key: String
    var command: String
    var when: String?

    init(key: String, command: String, when: String? = nil) {
        self.key = key
        self.command = command
        self.when = when
    }

    /// Rules that read the same after parsing ("cmd+k" and "meta+k", "a&&b" and "a && b") are one rule.
    var identity: String {
        let key = KeybindingShortcut(parsing: self.key)?.input ?? self.key
        let when = self.when.map { KeybindingWhen(parsing: $0)?.expression ?? $0 }
        return [command, key, when ?? "\u{0}"].joined(separator: "\u{1}")
    }

    func isSame(as other: KeybindingRule) -> Bool { identity == other.identity }
}

struct ResolvedKeybinding: Hashable {
    let command: KeybindingCommand
    let shortcut: KeybindingShortcut
    let when: KeybindingWhen?

    /// Nil for a rule with an unreadable key or condition, or a command tncode does not run.
    init?(_ rule: KeybindingRule) {
        let command = KeybindingCommand(rule.command)
        guard command.isSupported, let shortcut = KeybindingShortcut(parsing: rule.key) else { return nil }
        self.command = command
        self.shortcut = shortcut
        if let when = rule.when {
            guard let parsed = KeybindingWhen(parsing: when) else { return nil }
            self.when = parsed
        } else {
            self.when = nil
        }
    }

    var key: String { shortcut.input }
    var whenExpression: String { when?.expression ?? "" }

    func applies(in context: KeybindingContext) -> Bool { when?.evaluate(context) ?? true }

    /// T3 Code's shortcutForContext: when sending needs a modifier, ⌘ Enter for the opposite action is ⇧⌘ Enter.
    func shortcut(in context: KeybindingContext) -> KeybindingShortcut {
        guard context.composerRequiresModifier, command == .composerSendAlternate, shortcut.key == "enter",
              shortcut.mod, !shortcut.meta, !shortcut.ctrl, !shortcut.alt, !shortcut.shift else { return shortcut }
        var shifted = shortcut
        shifted.shift = true
        return shifted
    }

    func isSame(as other: ResolvedKeybinding) -> Bool {
        command == other.command && key == other.key && whenExpression == other.whenExpression
    }
}

// MARK: Key events

/// A key press as keybindings see it: the keys it can stand for and the modifiers held.
struct KeybindingEvent: Equatable {
    var keys: Set<String>
    /// The key a recorded chord names: the special key, or the character without Shift.
    var primaryKey: String?
    var command = false
    var control = false
    var option = false
    var shift = false

    init(keys: Set<String>, primaryKey: String? = nil, command: Bool = false, control: Bool = false,
         option: Bool = false, shift: Bool = false) {
        self.keys = keys
        self.primaryKey = primaryKey ?? keys.first
        self.command = command
        self.control = control
        self.option = option
        self.shift = shift
    }

    init(_ event: NSEvent) {
        let flags = event.modifierFlags
        command = flags.contains(.command)
        control = flags.contains(.control)
        option = flags.contains(.option)
        shift = flags.contains(.shift)
        if let special = Self.specialKeys[Int(event.keyCode)] {
            keys = [special]
            primaryKey = special
            return
        }
        var keys = Set<String>()
        // Without Shift, so ⇧⌘[ reads as "[" and ⇧⌘1 as "1" on every layout.
        let plain = event.type == .keyDown || event.type == .keyUp
            ? event.characters(byApplyingModifiers: [])?.lowercased() : nil
        let shifted = event.charactersIgnoringModifiers?.lowercased()
        for candidate in [plain, shifted] {
            if let candidate, candidate.count == 1 { keys.insert(candidate) }
        }
        var primary = [plain, shifted].compactMap { $0 }.first { $0.count == 1 }
        // Layouts without Latin letters still reach the US key in the same place.
        if let physical = Self.usKeys[Int(event.keyCode)], !keys.contains(where: { $0.allSatisfy(\.isASCII) }) {
            keys.insert(physical)
            primary = physical
        }
        self.keys = keys
        primaryKey = primary
    }

    /// The chord Settings records for this press (T3 Code's keybindingFromKeyboardEvent), or nil for a key
    /// keybindings cannot name.
    var recorded: String? {
        guard let primaryKey, let token = Self.recordableToken(primaryKey) else { return nil }
        var parts: [String] = []
        if command { parts.append("mod") }
        if control { parts.append("ctrl") }
        if option { parts.append("alt") }
        if shift { parts.append("shift") }
        return (parts + [token]).joined(separator: "+")
    }

    private static func recordableToken(_ key: String) -> String? {
        switch key {
        case " ": return "space"
        case "escape": return "esc"
        case "arrowup", "arrowdown", "arrowleft", "arrowright", "enter", "tab", "backspace", "delete", "home", "end",
             "pageup", "pagedown":
            return key
        default:
            if key.count == 1 { return key }
            if key.hasPrefix("f"), let number = Int(key.dropFirst()), (1...99).contains(number) { return key }
            return nil
        }
    }

    static let specialKeys: [Int: String] = [
        kVK_Return: "enter", kVK_ANSI_KeypadEnter: "enter", kVK_Tab: "tab", kVK_Space: " ", kVK_Delete: "backspace",
        kVK_ForwardDelete: "delete", kVK_Escape: "escape", kVK_LeftArrow: "arrowleft", kVK_RightArrow: "arrowright",
        kVK_UpArrow: "arrowup", kVK_DownArrow: "arrowdown", kVK_Home: "home", kVK_End: "end", kVK_PageUp: "pageup",
        kVK_PageDown: "pagedown", kVK_F1: "f1", kVK_F2: "f2", kVK_F3: "f3", kVK_F4: "f4", kVK_F5: "f5", kVK_F6: "f6",
        kVK_F7: "f7", kVK_F8: "f8", kVK_F9: "f9", kVK_F10: "f10", kVK_F11: "f11", kVK_F12: "f12", kVK_F13: "f13",
        kVK_F14: "f14", kVK_F15: "f15", kVK_F16: "f16", kVK_F17: "f17", kVK_F18: "f18", kVK_F19: "f19", kVK_F20: "f20"
    ]

    /// The US layout's key at each position.
    static let usKeys: [Int: String] = [
        kVK_ANSI_A: "a", kVK_ANSI_B: "b", kVK_ANSI_C: "c", kVK_ANSI_D: "d", kVK_ANSI_E: "e", kVK_ANSI_F: "f",
        kVK_ANSI_G: "g", kVK_ANSI_H: "h", kVK_ANSI_I: "i", kVK_ANSI_J: "j", kVK_ANSI_K: "k", kVK_ANSI_L: "l",
        kVK_ANSI_M: "m", kVK_ANSI_N: "n", kVK_ANSI_O: "o", kVK_ANSI_P: "p", kVK_ANSI_Q: "q", kVK_ANSI_R: "r",
        kVK_ANSI_S: "s", kVK_ANSI_T: "t", kVK_ANSI_U: "u", kVK_ANSI_V: "v", kVK_ANSI_W: "w", kVK_ANSI_X: "x",
        kVK_ANSI_Y: "y", kVK_ANSI_Z: "z", kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
        kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]", kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'",
        kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/", kVK_ANSI_Backslash: "\\",
        kVK_ANSI_Grave: "`", kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "="
    ]
}

// MARK: Resolved configuration

/// The keybindings in effect: tncode's defaults with keybindings.json's rules after them.
struct KeybindingConfig: Equatable {
    static let maxCount = 256

    let bindings: [ResolvedKeybinding]

    static let defaults = KeybindingConfig(bindings: KeybindingCommand.defaultBindings)

    /// T3 Code's mergeWithDefaultKeybindings: a command with saved rules drops all its defaults.
    init(custom: [ResolvedKeybinding]) {
        guard !custom.isEmpty else {
            bindings = KeybindingCommand.defaultBindings
            return
        }
        let overridden = Set(custom.map(\.command))
        let merged = KeybindingCommand.defaultBindings.filter { !overridden.contains($0.command) } + custom
        bindings = Array(merged.suffix(Self.maxCount))
    }

    init(bindings: [ResolvedKeybinding]) { self.bindings = bindings }

    /// T3 Code's resolveShortcutCommand: the last rule whose condition holds and whose chord matches.
    func command(for event: KeybindingEvent, in context: KeybindingContext) -> KeybindingCommand? {
        bindings.last { $0.applies(in: context) && $0.shortcut(in: context).matches(event) }?.command
    }

    func command(for event: NSEvent, in context: KeybindingContext) -> KeybindingCommand? {
        guard event.type == .keyDown else { return nil }
        return command(for: KeybindingEvent(event), in: context)
    }

    /// T3 Code's effectiveShortcutsForCommand: chords that reach `command` in `context`, latest first.
    func shortcuts(for command: KeybindingCommand, in context: KeybindingContext = .init()) -> [KeybindingShortcut] {
        var claimed = Set<String>()
        var effective: [KeybindingShortcut] = []
        for binding in bindings.reversed() where binding.applies(in: context) {
            let shortcut = binding.shortcut(in: context)
            guard claimed.insert(shortcut.conflictKey).inserted else { continue }
            if binding.command == command { effective.append(shortcut) }
        }
        return effective
    }

    func shortcut(for command: KeybindingCommand, in context: KeybindingContext = .init()) -> KeybindingShortcut? {
        shortcuts(for: command, in: context).first
    }

    /// "⇧⌘B", or nil when the command has no key there.
    func label(for command: KeybindingCommand, in context: KeybindingContext = .init()) -> String? {
        shortcut(for: command, in: context)?.label
    }

    /// `text` with " (⇧⌘B)" after it when the command has a key.
    func hint(_ text: String, for command: KeybindingCommand, in context: KeybindingContext = .init()) -> String {
        label(for: command, in: context).map { "\(text) (\($0))" } ?? text
    }
}

// MARK: keybindings.json

/// keybindings.json: a JSON array of `{ "key", "command", "when" }`. Entries tncode cannot read are kept as written.
struct KeybindingsFile {
    enum Entry {
        case rule(KeybindingRule)
        case other(Any)

        var rule: KeybindingRule? {
            if case .rule(let rule) = self { return rule }
            return nil
        }
    }

    struct Failure: Error, Equatable {
        let detail: String
    }

    var entries: [Entry]

    init(entries: [Entry] = []) { self.entries = entries }

    init(rules: [KeybindingRule]) { entries = rules.map(Entry.rule) }

    init(data: Data) throws {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            throw Failure(detail: "expected JSON array")
        }
        entries = array.map { value in
            guard let object = value as? [String: Any], let key = object["key"] as? String,
                  let command = object["command"] as? String, key.count <= 64, command.count <= 64 else {
                return .other(value)
            }
            let when = object["when"]
            guard when == nil || when is String else { return .other(value) }
            let trimmedWhen = (when as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rule = KeybindingRule(key: key.trimmingCharacters(in: .whitespacesAndNewlines),
                                      command: command.trimmingCharacters(in: .whitespacesAndNewlines), when: trimmedWhen)
            guard !rule.key.isEmpty, (trimmedWhen?.count ?? 0) <= 256, trimmedWhen?.isEmpty != true,
                  ResolvedKeybinding(rule) != nil else { return .other(value) }
            return .rule(rule)
        }
    }

    var rules: [KeybindingRule] { entries.compactMap(\.rule) }

    var bindings: [ResolvedKeybinding] {
        Array(rules.compactMap(ResolvedKeybinding.init).suffix(KeybindingConfig.maxCount))
    }

    /// T3 Code's upsertKeybindingRule. Saving the first rule for a command copies its other visible defaults,
    /// since a saved rule replaces every default of its command.
    mutating func upsert(_ rule: KeybindingRule, replacing target: KeybindingRule?) throws {
        let rules = self.rules
        var siblings: [KeybindingRule] = []
        let replacesDefault = target.map { target in
            target.command == rule.command && KeybindingCommand.defaultRules.contains { $0.isSame(as: target) }
        } ?? true
        if replacesDefault, !rules.contains(where: { $0.command == rule.command }), ResolvedKeybinding(rule) != nil {
            let visible = KeybindingConfig(custom: bindings).bindings.filter { $0.command.rawValue == rule.command }
            siblings = KeybindingCommand.defaultRules.filter { entry in
                guard entry.command == rule.command, !(target.map(entry.isSame) ?? false), !entry.isSame(as: rule),
                      let resolved = ResolvedKeybinding(entry) else { return false }
                return visible.contains { $0.isSame(as: resolved) }
            }
        }
        let retained = entries.filter { entry in
            guard let existing = entry.rule else { return true }
            return !(target.map(existing.isSame) ?? false) && !existing.isSame(as: rule)
        }
        let slots = KeybindingConfig.maxCount - 1
        if !siblings.isEmpty, retained.count + siblings.count > slots {
            throw Failure(detail: "Not enough room to save this shortcut and its inherited shortcuts.")
        }
        entries = siblings.map(Entry.rule) + retained.suffix(slots) + [.rule(rule)]
    }

    mutating func remove(_ target: KeybindingRule) {
        entries.removeAll { $0.rule?.isSame(as: target) == true }
    }

    /// Pretty JSON with two-space indents, each rule's fields in T3 Code's order.
    func encoded() -> Data {
        guard !entries.isEmpty else { return Data("[]\n".utf8) }
        let items = entries.map { entry -> String in
            switch entry {
            case .rule(let rule):
                var fields = ["    \"key\": \(Self.quoted(rule.key))", "    \"command\": \(Self.quoted(rule.command))"]
                if let when = rule.when { fields.append("    \"when\": \(Self.quoted(when))") }
                return "  {\n" + fields.joined(separator: ",\n") + "\n  }"
            case .other(let value):
                let data = (try? JSONSerialization.data(withJSONObject: value,
                                                        options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed,
                                                                  .withoutEscapingSlashes])) ?? Data("null".utf8)
                let text = String(decoding: data, as: UTF8.self)
                return text.split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "  " + $0 }.joined(separator: "\n")
            }
        }
        return Data(("[\n" + items.joined(separator: ",\n") + "\n]\n").utf8)
    }

    private static func quoted(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
            ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Reads and writes `keybindings.json` in the data folder, like T3 Code's `~/.t3/userdata/keybindings.json`.
@MainActor
final class KeybindingStore: ObservableObject {
    nonisolated static let fileName = "keybindings.json"

    let fileURL: URL
    @Published private(set) var config = KeybindingConfig.defaults
    /// Why keybindings.json could not be read; the defaults apply meanwhile.
    @Published private(set) var loadFailure: String?
    private var activation: AnyCancellable?
    private var rowsCache: (config: KeybindingConfig, sendShortcut: ComposerSendShortcut, rows: [KeybindingRow])?

    init(root: URL) {
        fileURL = root.appendingPathComponent(Self.fileName)
        reload()
        // Picks up edits made in another app to keybindings.json.
        activation = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.reload() } }
        countChanges(as: "KeybindingStore change")
    }

    func reload() {
        guard let data = try? Data(contentsOf: fileURL) else {
            apply(KeybindingConfig.defaults, failure: nil)
            return
        }
        do {
            let file = try KeybindingsFile(data: data)
            apply(KeybindingConfig(custom: file.bindings), failure: nil)
        } catch let failure as KeybindingsFile.Failure {
            apply(.defaults, failure: failure.detail)
        } catch {
            apply(.defaults, failure: error.localizedDescription)
        }
    }

    private func apply(_ config: KeybindingConfig, failure: String?) {
        if self.config != config { self.config = config }
        if loadFailure != failure { loadFailure = failure }
    }

    private func readFile() throws -> KeybindingsFile {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return KeybindingsFile() }
        return try KeybindingsFile(data: Data(contentsOf: fileURL))
    }

    private func write(_ file: KeybindingsFile) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try file.encoded().write(to: fileURL, options: .atomic)
        reload()
    }

    /// Saves `rule`, in place of `target` when one is given.
    func save(_ rule: KeybindingRule, replacing target: KeybindingRule?) throws {
        var file = try readFile()
        try file.upsert(rule, replacing: target)
        try write(file)
    }

    func remove(_ target: KeybindingRule) throws {
        var file = try readFile()
        file.remove(target)
        try write(file)
    }

    /// Settings › Keybindings' rows for the current keybindings, kept until they change.
    func rows(sendShortcut: ComposerSendShortcut) -> [KeybindingRow] {
        if let rowsCache, rowsCache.config == config, rowsCache.sendShortcut == sendShortcut { return rowsCache.rows }
        let rows = KeybindingRow.rows(for: config, sendShortcut: sendShortcut)
        rowsCache = (config, sendShortcut, rows)
        return rows
    }

    /// The file to open in an editor. A missing file is written with the defaults first, as T3 Code does at launch.
    func editableFileURL() throws -> URL {
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            try write(KeybindingsFile(rules: KeybindingCommand.defaultRules))
        }
        return fileURL
    }
}

// MARK: Settings rows

/// One rule as Settings › Keybindings lists it (T3 Code's KeybindingRow).
struct KeybindingRow: Identifiable, Equatable {
    enum Source: String { case `default` = "Default", custom = "Custom" }

    let id: String
    let command: KeybindingCommand
    /// "mod+shift+b"
    let key: String
    /// The condition as an expression, "" for always.
    let when: String
    let source: Source
    /// A default turned off with `when: "false"`.
    let isUnassigned: Bool
    let defaultKey: String?
    let defaultWhen: String
    let binding: ResolvedKeybinding
    var conflicts: [String] = []
    /// The chords that reach this rule's command, for the command picker.
    let previewLabels: [String]

    /// The rule as keybindings.json holds it, to replace or remove.
    var rule: KeybindingRule { KeybindingRule(key: key, command: command.rawValue, when: when.isEmpty ? nil : when) }

    static func rowID(command: KeybindingCommand, key: String, when: String) -> String {
        "\(command.rawValue)\u{0}\(key)\u{0}\(when)"
    }

    /// T3 Code's buildKeybindingRows.
    static func rows(for config: KeybindingConfig, sendShortcut: ComposerSendShortcut = .initial) -> [KeybindingRow] {
        let bindings = config.bindings
        // Multiline sending can use either chord; Settings has no prompt to decide.
        let modifierModes: [Bool] = switch sendShortcut {
        case .enter: [false]
        case .commandForMultiline: [false, true]
        case .commandAlways: [true]
        }
        var previewLabels = Array(repeating: [String](), count: bindings.count)
        for requiresModifier in modifierModes {
            let context = KeybindingContext(composerRequiresModifier: requiresModifier)
            var later = Set<String>()
            for index in bindings.indices.reversed() {
                let binding = bindings[index]
                let when = binding.whenExpression
                if when == "false" { continue }
                let key = binding.shortcut(in: context).conflictKey
                let conditionKey = "\(key):\(when == "true" ? "" : when)"
                if !later.contains("\(key):"), !later.contains(conditionKey) {
                    let label = binding.shortcut(in: context).label
                    if !previewLabels[index].contains(label) { previewLabels[index].append(label) }
                }
                later.insert(conditionKey)
            }
        }
        var order: [String] = []
        var rowsByID: [String: KeybindingRow] = [:]
        for (index, binding) in bindings.enumerated() {
            let defaultBinding = defaultBinding(for: binding, in: bindings)
            let id = rowID(command: binding.command, key: binding.key, when: binding.whenExpression)
            if rowsByID[id] == nil { order.append(id) }
            rowsByID[id] = KeybindingRow(
                id: id, command: binding.command, key: binding.key, when: binding.whenExpression,
                source: KeybindingCommand.defaultBindings.contains { $0.isSame(as: binding) } ? .default : .custom,
                isUnassigned: binding.whenExpression == "false" && defaultBinding?.key == binding.key,
                defaultKey: defaultBinding?.key, defaultWhen: defaultBinding?.whenExpression ?? "",
                binding: binding, previewLabels: previewLabels[index])
        }
        let rows = order.compactMap { rowsByID[$0] }
        return rows.map { row in
            var row = row
            row.conflicts = conflicts(in: rows, rowID: row.id, key: row.key, when: row.when)
            return row
        }.sorted { left, right in
            if left.command != right.command {
                return KeybindingCommand.ordered(left.command, right.command) { $0.rawValue }
            }
            return left.key < right.key
        }
    }

    /// T3 Code's defaultBindingForBinding: the default an edited rule came from, as far as it can tell.
    private static func defaultBinding(for binding: ResolvedKeybinding,
                                       in bindings: [ResolvedKeybinding]) -> ResolvedKeybinding? {
        let defaults = KeybindingCommand.defaultBindings
        let isBound = { (entry: ResolvedKeybinding) in
            bindings.contains { other in
                other.command == entry.command && other.key == entry.key
                    && [entry.whenExpression, "false"].contains(other.whenExpression)
            }
        }
        let find = { (matches: (ResolvedKeybinding) -> Bool) in
            defaults.first { matches($0) && !isBound($0) } ?? defaults.first(where: matches)
        }
        if let exact = defaults.first(where: { $0.isSame(as: binding) }) { return exact }
        if binding.whenExpression == "false",
           let unassigned = defaults.first(where: { $0.command == binding.command && $0.key == binding.key }) {
            return unassigned
        }
        return find { $0.command == binding.command && $0.whenExpression == binding.whenExpression }
            ?? find { $0.command == binding.command }
    }

    private static func conditionsOverlap(_ left: String, _ right: String) -> Bool {
        if left == "false" || right == "false" { return false }
        return left.isEmpty || right.isEmpty || left == right
    }

    /// T3 Code's keybindingConflictLabels: other commands on the same chord whose conditions can both hold.
    static func conflicts(in rows: [KeybindingRow], rowID: String, key: String, when: String) -> [String] {
        guard !key.trimmingCharacters(in: .whitespaces).isEmpty,
              let shortcut = KeybindingShortcut(parsing: key) else { return [] }
        let conflictKey = shortcut.conflictKey
        let labels = rows.filter {
            $0.id != rowID && $0.binding.shortcut.conflictKey == conflictKey && conditionsOverlap($0.when, when)
        }.map(\.command.title)
        return Array(Set(labels)).sorted()
    }

    /// T3 Code's filterKeybindingRows.
    static func filter(_ rows: [KeybindingRow], query: String) -> [KeybindingRow] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return rows }
        return rows.filter { row in
            [row.command.rawValue, row.command.title, row.command.englishTitle, row.key, row.when, row.source.rawValue,
             NSLocalizedString(row.source.rawValue, comment: "Keybinding source")]
                .contains { $0.lowercased().contains(query) }
        }
    }
}

/// A titled list of rows on the Keybindings page (T3 Code's KEYBINDING_GROUPS).
struct KeybindingGroup: Identifiable, Equatable {
    let id: String
    let title: String
    let rows: [KeybindingRow]

    private static let groups: [(id: String, title: String, prefixes: [String])] = [
        ("navigation", "Navigation", ["sidebar", "rightPanel", "commandPalette", "filePicker", "projectSearch", "editor"]),
        ("threads", "Threads", ["thread", "chat", "pullRequest"]),
        ("composer", "Composer", ["composer", "modelPicker"]),
        ("terminal", "Terminal", ["terminal"]),
        ("preview", "Preview & diff", ["preview", "diff"]),
        ("appearance", "Appearance", ["theme", "appearance", "themeEditor"]),
        ("scripts", "Project scripts", ["script"])
    ]

    static func groups(for rows: [KeybindingRow]) -> [KeybindingGroup] {
        var buckets: [String: [KeybindingRow]] = [:]
        for row in rows {
            let prefix = String(row.command.rawValue.split(separator: ".").first ?? "")
            let id = groups.first { $0.prefixes.contains(prefix) }?.id ?? "other"
            buckets[id, default: []].append(row)
        }
        return (groups.map { ($0.id, $0.title) } + [("other", "Other")]).compactMap { id, title in
            buckets[id].map { KeybindingGroup(id: id, title: title, rows: $0) }
        }
    }
}

extension KeybindingCommand {
    /// Commands the New keybinding picker offers: every supported command, by label (T3 Code's
    /// buildKeybindingCommandOptions).
    static func options(for config: KeybindingConfig) -> [KeybindingCommand] {
        let commands = supported.union(config.bindings.map(\.command))
        return commands.sorted { ordered($0, $1) { $0.title } }
    }
}

private struct KeybindingConfigKey: EnvironmentKey {
    static let defaultValue = KeybindingConfig.defaults
}

extension EnvironmentValues {
    /// The keybindings in effect, for key handlers and shortcut hints below the workspace and Settings.
    var keybindings: KeybindingConfig {
        get { self[KeybindingConfigKey.self] }
        set { self[KeybindingConfigKey.self] = newValue }
    }
}

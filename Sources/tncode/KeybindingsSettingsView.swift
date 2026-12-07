import AppKit
import Carbon
import SwiftUI

// Settings › Keybindings, after T3 Code's components/settings/KeybindingsSettings.tsx.

struct KeybindingsSettingsView: View {
    @ObservedObject var store: KeybindingStore
    @AppStorage(ComposerSendShortcut.key) private var sendShortcut = ComposerSendShortcut.initial
    @AppStorage(ExternalEditor.storageKey) private var preferredEditor = ""
    @Environment(\.settingsDestination) private var destination
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @State private var query = ""
    @State private var adding = false
    @State private var failure: Failure?
    @State private var stacked = false
    @FocusState private var searchFocused: Bool

    struct Failure: Equatable {
        let title: String
        let detail: String
    }

    /// The scroll target of a command's first row, for settings search.
    static func anchorID(_ command: KeybindingCommand) -> String { "keybinding-\(command.rawValue)" }

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingsSettingsView.body")
        let allRows = store.rows(sendShortcut: sendShortcut)
        let rows = KeybindingRow.filter(allRows, query: query)
        SettingsColumnLayout(spacing: 32) {
            SettingsSection("Keybindings") {
                toolbar
            }
            .id(SettingsAnchor.keybindings)
            if let loadFailure = store.loadFailure {
                SettingsMessage(String(localized: "keybindings.json could not be read (\(loadFailure)). The default keybindings apply until it is fixed."))
                    .accessibilityIdentifier("keybindings-load-failure")
            }
            if let failure {
                VStack(alignment: .leading, spacing: 2) {
                    SettingsMessage(failure.title)
                    Text(verbatim: failure.detail)
                        .t3Font(size: 12)
                        .foregroundStyle(palette.mutedForeground)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("keybindings-failure")
            }
            if adding {
                SettingsSection {
                    NewKeybindingRow(allRows: allRows, options: KeybindingCommand.options(for: store.config),
                                     save: { save($0, replacing: nil) }, cancel: { adding = false })
                }
            }
            // Equatable, so the rows redraw only when the keybindings, the search or the layout change, not on
            // every workspace update that redraws Settings.
            KeybindingGroupsList(rows: rows, allRows: allRows, target: destination?.keybinding, stacked: stacked,
                                 actions: KeybindingRowActions(
                                    save: { rule, row in save(rule, replacing: row.rule) },
                                    reset: reset, unassign: unassign, remove: remove))
                .equatable()
        }
        // Rows put the key under the title below 512pt, like SettingsRow; the cards have a 1pt border.
        .onGeometryChange(for: Bool.self) { $0.size.width - 2 < 512 } action: { stacked = $0 }
        .onAppear { clearQueryForSearchTarget() }
        .onChange(of: destination) { _, _ in clearQueryForSearchTarget() }
    }

    /// Search box, Add keybinding and the file button, in the page's first card.
    private var toolbar: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingsSettingsView.toolbar")
        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                LucideIcon(.search, size: 14)
                    .foregroundStyle(palette.mutedForeground.opacity(0.8))
                    .accessibilityHidden(true)
                TextField("Search keybindings", text: $query, prompt: Text("Search keybindings"))
                    .textFieldStyle(.plain)
                    .t3Font(size: 14)
                    .focused($searchFocused)
                    .onKeyPress(.escape) {
                        // Escape clears the search first, then leaves the field.
                        if query.isEmpty { searchFocused = false } else { query = "" }
                        return .handled
                    }
                    .accessibilityIdentifier("keybindings-search")
            }
            .modifier(T3FieldChrome(height: 32, focused: searchFocused))
            .frame(maxWidth: .infinity)
            Button {
                adding = true
            } label: {
                HStack(spacing: 8) {
                    LucideIcon(.plus, size: 16).accessibilityHidden(true)
                    Text("Add keybinding")
                }
            }
            .buttonStyle(KeybindingButtonStyle(kind: .outline, size: .regular))
            .disabled(adding)
            .accessibilityIdentifier("keybindings-add")
            Button(action: openFile) {
                LucideIcon(.fileBraces, size: 16)
            }
            .buttonStyle(KeybindingButtonStyle(kind: .outline, size: .icon))
            .help("Open keybindings.json")
            .accessibilityLabel("Open keybindings.json")
            .accessibilityIdentifier("keybindings-open-file")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func clearQueryForSearchTarget() {
        if destination?.keybinding != nil { query = "" }
    }

    // MARK: Changes

    @discardableResult
    private func save(_ rule: KeybindingRule, replacing target: KeybindingRule?) -> Bool {
        let rule = KeybindingRule(key: rule.key.trimmingCharacters(in: .whitespaces), command: rule.command,
                                  when: rule.when.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 })
        do {
            try store.save(rule, replacing: target)
            failure = nil
            adding = false
            return true
        } catch {
            failure = Failure(title: String(localized: "Unable to save keybinding"),
                              detail: Self.detail(error) ?? String(localized: "The keybinding was not saved."))
            return false
        }
    }

    private func unassign(_ row: KeybindingRow) {
        guard row.source == .default else { return }
        save(KeybindingRule(key: row.key, command: row.command.rawValue, when: "false"), replacing: row.rule)
    }

    private func reset(_ row: KeybindingRow) {
        guard let key = row.defaultKey else { return }
        save(KeybindingRule(key: key, command: row.command.rawValue, when: row.defaultWhen.isEmpty ? nil : row.defaultWhen),
             replacing: row.rule)
    }

    private func remove(_ row: KeybindingRow) {
        do {
            try store.remove(row.rule)
            failure = nil
        } catch {
            failure = Failure(title: String(localized: "Unable to remove keybinding"),
                              detail: Self.detail(error) ?? String(localized: "The keybinding was not removed."))
        }
    }

    /// keybindings.json in the preferred editor, written with the defaults first when it does not exist yet.
    private func openFile() {
        let fail = { (detail: String?) in
            failure = Failure(title: String(localized: "Unable to open keybindings file"),
                              detail: detail ?? String(localized: "The keybindings file was not opened."))
        }
        let url: URL
        do {
            url = try store.editableFileURL()
        } catch {
            fail(Self.detail(error))
            return
        }
        failure = nil
        if let preferred = ExternalEditor.preferred(preferredEditor), preferred.editor != .fileManager {
            NSWorkspace.shared.open([url], withApplicationAt: preferred.app,
                                    configuration: NSWorkspace.OpenConfiguration()) { _, error in
                guard let error else { return }
                Task { @MainActor in fail(error.localizedDescription) }
            }
        } else if !NSWorkspace.shared.open(url) {
            fail(nil)
        }
    }

    private static func detail(_ error: Error) -> String? {
        if let failure = error as? KeybindingsFile.Failure { return failure.detail }
        let text = error.localizedDescription
        return text.isEmpty ? nil : text
    }
}

// MARK: Rows

/// What a row's Save button and menu do.
private struct KeybindingRowActions {
    let save: (KeybindingRule, KeybindingRow) -> Void
    let reset: (KeybindingRow) -> Void
    let unassign: (KeybindingRow) -> Void
    let remove: (KeybindingRow) -> Void
}

/// The grouped rows, or the empty search result.
private struct KeybindingGroupsList: View, Equatable {
    let rows: [KeybindingRow]
    let allRows: [KeybindingRow]
    /// The command settings search opened the page on.
    let target: KeybindingCommand?
    let stacked: Bool
    let actions: KeybindingRowActions
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    static func == (left: Self, right: Self) -> Bool {
        left.rows == right.rows && left.allRows == right.allRows && left.target == right.target
            && left.stacked == right.stacked
    }

    private struct Item: Identifiable {
        let id: String
        let index: Int
        let row: KeybindingRow
        let isAnchor: Bool
    }

    private static func items(_ rows: [KeybindingRow], anchored: Set<String>) -> [Item] {
        rows.enumerated().map { index, row in
            let anchor = anchored.contains(row.id)
            return Item(id: anchor ? KeybindingsSettingsView.anchorID(row.command) : row.id, index: index, row: row,
                        isAnchor: anchor)
        }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingGroupsList.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let groups = KeybindingGroup.groups(for: rows)
        var seen = Set<KeybindingCommand>()
        // Each command's first row, which settings search scrolls to.
        let anchored = Set(rows.filter { seen.insert($0.command).inserted }.map(\.id))
        if groups.isEmpty {
            SettingsSection {
                Text("No keybindings match your search.")
                    .t3Font(size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                    .accessibilityIdentifier("keybindings-empty")
            }
        } else {
            // Its own column: behind `.equatable()` the sections would otherwise be drawn over each other.
            SettingsColumnLayout(spacing: 32) {
                ForEach(groups) { group in
                    SettingsSection(group.title) {
                        ForEach(Self.items(group.rows, anchored: anchored)) { item in
                            let row = item.row
                            SettingsColumnLayout(spacing: 0) {
                                if item.index > 0 { SettingsDivider() }
                                KeybindingSettingsRow(
                                    row: row, allRows: allRows, highlighted: item.isAnchor && target == row.command,
                                    stacked: stacked, palette: palette,
                                    save: { actions.save($0, row) },
                                    reset: { actions.reset(row) }, unassign: { actions.unassign(row) },
                                    remove: { actions.remove(row) })
                                    // A saved change makes a new row with fresh drafts.
                                    .id(row.id)
                            }
                        }
                    }
                }
            }
        }
    }
}

/// `t3Popup` attached only while open: a closed popup costs a row nothing.
private struct OpenOnlyPopup<Popup: View>: ViewModifier {
    @Binding var isPresented: Bool
    let placement: T3PopupPlacement
    @ViewBuilder let popup: () -> Popup

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("OpenOnlyPopup.body")
        if isPresented {
            content.t3Popup(isPresented: $isPresented, placement: placement, content: popup)
        } else {
            content
        }
    }
}

/// One rule: the command and its badge, the When clause, and the key with its Save button
/// (KeybindingSettingsRow).
private struct KeybindingSettingsRow: View {
    let row: KeybindingRow
    let allRows: [KeybindingRow]
    let highlighted: Bool
    let stacked: Bool
    let palette: T3Palette
    let save: (KeybindingRule) -> Void
    let reset: () -> Void
    let unassign: () -> Void
    let remove: () -> Void
    @State private var keyDraft: String
    @State private var whenDraft: KeybindingWhen?
    @State private var recording = false
    @State private var whenValid = true
    @State private var hovering = false
    @State private var menuOpen = false

    init(row: KeybindingRow, allRows: [KeybindingRow], highlighted: Bool, stacked: Bool, palette: T3Palette,
         save: @escaping (KeybindingRule) -> Void, reset: @escaping () -> Void, unassign: @escaping () -> Void,
         remove: @escaping () -> Void) {
        self.row = row
        self.allRows = allRows
        self.highlighted = highlighted
        self.stacked = stacked
        self.palette = palette
        self.save = save
        self.reset = reset
        self.unassign = unassign
        self.remove = remove
        _keyDraft = State(initialValue: row.key)
        _whenDraft = State(initialValue: row.binding.when)
    }

    private var whenExpression: String { whenDraft?.expression ?? "" }
    private var dirty: Bool { keyDraft != row.key || whenExpression != row.when }
    /// The saved rule's conflicts, or the draft's while it is edited.
    private var conflicts: [String] {
        dirty ? KeybindingRow.conflicts(in: allRows, rowID: row.id, key: keyDraft, when: whenExpression) : row.conflicts
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingSettingsRow.body")
        Group {
            if stacked {
                VStack(alignment: .leading, spacing: 12) {
                    rowText
                    rowControls
                }
            } else {
                HStack(alignment: .center, spacing: 32) {
                    rowText
                    rowControls
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .background {
            if highlighted { SettingsHitRing().padding(6).accessibilityHidden(true) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("keybinding-row-\(row.command.rawValue)")
    }

    private var rowText: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingSettingsRow.rowText")
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                // The command's name as a tooltip, set up only on the row under the pointer.
                if hovering {
                    title.help(Text(verbatim: row.command.rawValue))
                } else {
                    title
                }
                Color.clear.frame(width: 20, height: 20)
            }
            .frame(minHeight: 20)
            if row.isUnassigned && !dirty {
                Text("No keyboard shortcut assigned. Click Unassigned to set one.")
                    .t3Font(size: 12)
                    .foregroundStyle(palette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                KeybindingWhenRow(
                    expression: whenExpression, value: whenDraft,
                    editLabel: String(localized: "Edit when clause for \(row.command.title)"),
                    identifier: "keybinding-when-\(row.id)", palette: palette, hoverable: hovering,
                    change: { whenDraft = $0 }, validity: { whenValid = $0 })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rowControls: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingSettingsRow.rowControls")
        return HStack(spacing: 6) {
            KeybindingConflictWarning(labels: conflicts)
            rowMenu
                .opacity(hovering || menuOpen ? 1 : 0)
            keyControl
                .padding(.trailing, -6)
        }
        .fixedSize(horizontal: !stacked, vertical: false)
    }

    private var title: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingSettingsRow.title")
        return HStack(spacing: 8) {
            Text(verbatim: row.command.title)
                .t3Font(size: 14, weight: .medium)
                .foregroundStyle(palette.foreground)
            if row.source == .custom { T3OutlineBadge(title: "Custom") }
        }
    }

    // MARK: Key

    @ViewBuilder
    private var keyControl: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingSettingsRow.keyControl")
        let showsPill = !recording && keyDraft == row.key && !row.key.isEmpty && !dirty
        if dirty {
            Button(String(localized: "Save")) {
                save(KeybindingRule(key: keyDraft, command: row.command.rawValue,
                                    when: whenExpression.isEmpty ? nil : whenExpression))
            }
            .buttonStyle(KeybindingButtonStyle(kind: .primary, size: .small))
            .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty || !whenValid)
            .accessibilityIdentifier("keybinding-save-\(row.id)")
        }
        if showsPill {
            KeybindingPill(shortcut: row.isUnassigned ? nil : row.binding.shortcut, palette: palette, hoverable: hovering) {
                recording = true
            }
                .accessibilityLabel(Text(String(localized: "Edit shortcut for \(row.command.title): \(row.isUnassigned ? String(localized: "Unassigned") : row.binding.shortcut.label)")))
                .accessibilityIdentifier("keybinding-key-\(row.command.rawValue)")
        } else {
            KeybindingRecorder(
                text: keyDraft, recording: recording, focusOnAppear: recording,
                label: String(localized: "Keybinding for \(row.command.title)"),
                focus: { recording = $0 },
                key: record)
                .frame(width: 176)
                .accessibilityIdentifier("keybinding-input-\(row.id)")
        }
    }

    /// T3 Code's captureKeybinding: Escape puts the saved key back; any other key becomes the draft.
    private func record(_ event: KeybindingEvent, isEscape: Bool) -> KeybindingCaptureOutcome {
        if isEscape {
            keyDraft = row.key
            recording = false
            if row.isUnassigned && whenExpression == row.defaultWhen { whenDraft = row.binding.when }
            return .finish
        }
        guard let chord = event.recorded else { return .stay }
        // Giving an unassigned row a key brings back its default condition.
        if row.isUnassigned && whenExpression == "false" { whenDraft = KeybindingWhen(parsing: row.defaultWhen) }
        keyDraft = chord
        recording = false
        return .stay
    }

    // MARK: Menu

    private var rowMenu: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingSettingsRow.rowMenu")
        return Button { menuOpen.toggle() } label: {
            LucideIcon(.ellipsis, size: 14)
        }
        .buttonStyle(KeybindingButtonStyle(kind: .ghostMuted, size: .iconSmall, pressed: menuOpen,
                                           hoverable: hovering || menuOpen))
        .modifier(OpenOnlyPopup(isPresented: $menuOpen, placement: .init(align: .end)) {
            T3Menu(items: menuItems, dismiss: { menuOpen = false })
        })
        .accessibilityLabel(Text(String(localized: "Actions for \(row.command.title)")))
        .accessibilityIdentifier("keybinding-actions-\(row.id)")
    }

    private var menuItems: [T3MenuItem] {
        let canReset = row.source == .custom && row.defaultKey != nil
        let canUnassign = row.source == .default
        // Reset to default is the way back; removing would drop the default for good.
        let canRemove = row.source != .default && !row.isUnassigned
        var items: [T3MenuItem] = []
        if canReset {
            items.append(.item("Reset to default", identifier: "keybinding-reset-\(row.id)", action: reset))
        }
        if canUnassign {
            items.append(.item("Unassign", destructive: true, identifier: "keybinding-unassign-\(row.id)",
                               action: unassign))
        }
        if canRemove {
            items.append(.item("Remove", destructive: true, identifier: "keybinding-remove-\(row.id)", action: remove))
        }
        return items
    }
}

/// The key a row runs on, as chips; a click starts recording a new one (KeybindingPill in a button).
private struct KeybindingPill: View {
    /// Nil for an unassigned row.
    let shortcut: KeybindingShortcut?
    let palette: T3Palette
    /// Whether the pointer is over the row, so the pill tracks it too.
    let hoverable: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingPill.body")
        if hoverable {
            pill.onHover { hovering = $0 }
        } else {
            pill
        }
    }

    private var pill: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingPill.pill")
        let hovering = hoverable && self.hovering
        return Button(action: action) {
            Group {
                if let shortcut {
                    HStack(spacing: 4) {
                        ForEach(Array(shortcut.pillParts.enumerated()), id: \.offset) { _, part in
                            T3Kbd(part)
                        }
                    }
                } else {
                    Text("Unassigned")
                        .t3Font(size: 14)
                        .foregroundStyle(palette.mutedForeground)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 28)
            .background {
                if hovering { RoundedRectangle(cornerRadius: 6).fill(palette.accentFill) }
            }
            .overlay {
                if hovering { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.border.opacity(0.7)) }
            }
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
    }
}

/// The Add keybinding row: a command picker, the key field, Save and Cancel (NewKeybindingSettingsRow).
private struct NewKeybindingRow: View {
    let allRows: [KeybindingRow]
    let options: [KeybindingCommand]
    let save: (KeybindingRule) -> Bool
    let cancel: () -> Void
    @State private var command: KeybindingCommand?
    @State private var keyDraft = ""
    @State private var whenDraft: KeybindingWhen?
    @State private var recording = false
    @State private var whenValid = true
    @State private var pickingCommand = true
    @State private var stacked = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private var whenExpression: String { whenDraft?.expression ?? "" }
    private var canSave: Bool { command != nil && !keyDraft.trimmingCharacters(in: .whitespaces).isEmpty && whenValid }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("NewKeybindingRow.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                             : AnyLayout(HStackLayout(alignment: .center, spacing: 32))
        layout {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("New keybinding")
                        .t3Font(size: 14, weight: .medium)
                        .foregroundStyle(palette.foreground)
                    Color.clear.frame(width: 20, height: 20)
                }
                .frame(minHeight: 20)
                KeybindingWhenRow(
                    expression: whenExpression, value: whenDraft,
                    editLabel: command.map { String(localized: "Edit when clause for \($0.title)") }
                        ?? String(localized: "Edit when clause for new keybinding"),
                    identifier: "keybinding-when-new", palette: palette,
                    change: { whenDraft = $0 }, validity: { whenValid = $0 })
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                commandPicker
                KeybindingConflictWarning(
                    labels: KeybindingRow.conflicts(in: allRows, rowID: "new", key: keyDraft, when: whenExpression))
                KeybindingRecorder(
                    text: keyDraft, recording: recording, focusOnAppear: false,
                    label: command.map { String(localized: "Keybinding for \($0.title)") }
                        ?? String(localized: "Keybinding for new keybinding"),
                    focus: { recording = $0 },
                    key: { event, isEscape in
                        if isEscape {
                            keyDraft = ""
                            recording = false
                            return .finish
                        }
                        guard let chord = event.recorded else { return .stay }
                        keyDraft = chord
                        recording = false
                        return .stay
                    })
                    .frame(width: 176)
                    .accessibilityIdentifier("keybinding-input-new")
                Button(String(localized: "Save")) {
                    guard let command else { return }
                    _ = save(KeybindingRule(key: keyDraft, command: command.rawValue,
                                            when: whenExpression.isEmpty ? nil : whenExpression))
                }
                .buttonStyle(KeybindingButtonStyle(kind: .primary, size: .small))
                .disabled(!canSave)
                .accessibilityIdentifier("keybinding-save-new")
                Button(action: cancel) {
                    LucideIcon(.x, size: 14)
                }
                .buttonStyle(KeybindingButtonStyle(kind: .ghostMuted, size: .iconSmall))
                .help("Cancel")
                .accessibilityLabel("Cancel new keybinding")
                .accessibilityIdentifier("keybinding-cancel-new")
            }
            .fixedSize(horizontal: !stacked, vertical: false)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(palette.muted.opacity(0.15))
        .onGeometryChange(for: Bool.self) { $0.size.width < 512 } action: { stacked = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("keybinding-new-row")
    }

    /// The command combobox: a search field over every command, each with the keys it already has.
    private var commandPicker: some View {
        let _ = DiagnosticActivity.shared.count("NewKeybindingRow.commandPicker")
        let palette = T3Palette(colorScheme, t3Themes)
        var shortcuts: [KeybindingCommand: [(label: String, when: String)]] = [:]
        for row in allRows {
            for label in row.previewLabels { shortcuts[row.command, default: []].append((label, row.when)) }
        }
        return Button { pickingCommand.toggle() } label: {
            HStack(spacing: 6) {
                Text(verbatim: command?.title ?? String(localized: "Command"))
                    .foregroundStyle(command == nil ? palette.mutedForeground : palette.foreground)
                    .lineLimit(1)
                Spacer(minLength: 0)
                LucideIcon(.chevronsUpDown, size: 14).foregroundStyle(palette.mutedForeground.opacity(0.8))
            }
            .t3Font(size: 14)
            .frame(width: 224 - 18, alignment: .leading)
            .modifier(T3FieldChrome(height: 28, pressed: pickingCommand))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Command")
        .accessibilityValue(Text(verbatim: command?.title ?? ""))
        .accessibilityIdentifier("keybinding-command-new")
        .t3Popup(isPresented: $pickingCommand, placement: .init(align: .start)) {
            T3Menu(items: options.map { option in
                T3MenuItem.custom(option.title, selected: option == command,
                                  identifier: "keybinding-command-option-\(option.rawValue)",
                                  action: { command = option }) {
                    HStack(alignment: .center, spacing: 12) {
                        Text(verbatim: option.title)
                            .t3Font(size: 14)
                            .foregroundStyle(palette.foreground)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if let keys = shortcuts[option] {
                            VStack(alignment: .trailing, spacing: 4) {
                                ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                                    T3Kbd(key.label).help(Text(verbatim: key.when))
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }, style: .combobox, width: 384, searchPrompt: "Search", dismiss: { pickingCommand = false })
        }
    }
}

/// "Conflicts with …" behind a warning triangle (KeybindingConflictWarning).
private struct KeybindingConflictWarning: View {
    let labels: [String]

    var body: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingConflictWarning.body")
        if !labels.isEmpty {
            let description = switch labels.count {
            case 1: String(localized: "Conflicts with \(labels[0]).")
            case 2, 3: String(localized: "Conflicts with \(labels.joined(separator: ", ")).")
            default: String(localized: "Conflicts with \(labels.prefix(3).joined(separator: ", ")), and more.")
            }
            KeybindingWarningIcon(
                label: description,
                detail: description + " " + String(localized: "The most recent matching binding wins when both conditions can apply."))
        }
    }
}

/// A 14pt warning triangle with its explanation as the tooltip (WarningTooltipIcon).
private struct KeybindingWarningIcon: View {
    let label: String
    let detail: String
    var size: CGFloat = 20
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingWarningIcon.body")
        let palette = T3Palette(colorScheme, t3Themes)
        LucideIcon(.triangleAlert, size: 14)
            .foregroundStyle(palette.warning)
            .frame(width: size, height: size)
            .background(hovering ? palette.warning.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 4))
            .onHover { hovering = $0 }
            .help(Text(verbatim: detail))
            .accessibilityElement()
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityHint(Text(verbatim: detail))
    }
}

// MARK: Key recorder

/// The key field (T3 Code's capture input): while it has focus every key press becomes the shortcut, menu
/// shortcuts included. Escape puts the previous key back and leaves the field.
private struct KeybindingRecorder: View {
    typealias Outcome = KeybindingCaptureOutcome

    let text: String
    let recording: Bool
    let focusOnAppear: Bool
    let label: String
    let focus: (Bool) -> Void
    let key: (KeybindingEvent, _ isEscape: Bool) -> Outcome
    @State private var focused = false
    /// Tells this field's capture view apart from another row's.
    @State private var captureID = UUID()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingRecorder.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let placeholder = recording ? String(localized: "Press shortcut") : String(localized: "Unassigned")
        let shown = recording ? "" : text
        ZStack(alignment: .leading) {
            Text(verbatim: shown.isEmpty ? placeholder : shown)
                .t3Font(size: 14, design: .monospaced)
                .foregroundStyle(shown.isEmpty ? palette.mutedForeground.opacity(0.72) : palette.foreground)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(true)
            KeyCapture(id: captureID, recording: recording, focusOnAppear: focusOnAppear, label: label, value: shown,
                       focus: { focused = $0; focus($0) }, key: key)
        }
        .modifier(T3FieldChrome(height: 28, focused: focused))
        .background {
            // Before menus and the window's other keys see them: ⌘W or ⌘K become the shortcut instead of running.
            WindowKeyMonitor { event, window in
                guard let capture = window.firstResponder as? KeybindingCaptureView, capture.captureID == captureID
                else { return false }
                return capture.handle(event)
            }
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
    }

    private struct KeyCapture: NSViewRepresentable {
        let id: UUID
        let recording: Bool
        let focusOnAppear: Bool
        let label: String
        let value: String
        let focus: (Bool) -> Void
        let key: (KeybindingEvent, Bool) -> Outcome

        func makeNSView(context: Context) -> KeybindingCaptureView {
            DiagnosticActivity.shared.count("KeyCapture.makeNSView")
            let view = KeybindingCaptureView()
            view.focusOnAppear = focusOnAppear
            update(view)
            return view
        }

        func updateNSView(_ view: KeybindingCaptureView, context: Context) {
            DiagnosticActivity.shared.count("KeyCapture.updateNSView")
            update(view)
        }

        private func update(_ view: KeybindingCaptureView) {
            view.captureID = id
            view.recording = recording
            view.onFocus = focus
            view.onKey = key
            view.setAccessibilityLabel(label)
            view.setAccessibilityValue(value)
        }
    }
}

/// The key field's focus. While it is the first responder, its recorder's `WindowKeyMonitor` hands it every key
/// press. Settings' own key handling stands aside while it has focus.
final class KeybindingCaptureView: NSView {
    var captureID: UUID?
    var recording = false
    var focusOnAppear = false
    var onFocus: ((Bool) -> Void)?
    var onKey: ((KeybindingEvent, Bool) -> KeybindingCaptureOutcome)?

    override var acceptsFirstResponder: Bool { true }
    override var focusRingType: NSFocusRingType { get { .none } set {} }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.textField)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        DiagnosticActivity.shared.count("KeybindingCaptureView.viewDidMoveToWindow")
        super.viewDidMoveToWindow()
        guard focusOnAppear, window != nil else { return }
        focusOnAppear = false
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
        }
    }

    override func becomeFirstResponder() -> Bool {
        onFocus?(true)
        return true
    }

    override func resignFirstResponder() -> Bool {
        onFocus?(false)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    /// Records `event`; false lets it through (Tab once a key is in the field).
    func handle(_ event: NSEvent) -> Bool {
        // Tab still moves on once a key is in the field.
        if event.keyCode == kVK_Tab, !recording { return false }
        guard !event.isARepeat || recording else { return true }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let isEscape = event.keyCode == kVK_Escape && modifiers.isEmpty
        if onKey?(KeybindingEvent(event), isEscape) == .finish, window?.firstResponder === self {
            window?.makeFirstResponder(nil)
        }
        return true
    }
}

/// What a key press in the key field does next: keep the focus, or give it up.
enum KeybindingCaptureOutcome { case stay, finish }

// MARK: When clauses

/// "When  [expression ▾]" under a row's title; the button opens the condition editor (KeybindingRowWhen).
private struct KeybindingWhenRow: View {
    let expression: String
    let value: KeybindingWhen?
    let editLabel: String
    let identifier: String
    let palette: T3Palette
    var hoverable = true
    let change: (KeybindingWhen?) -> Void
    let validity: (Bool) -> Void
    @State private var open = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingWhenRow.body")
        HStack(spacing: 6) {
            Text("When", comment: "Heading for keybinding conditions")
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground.opacity(0.7))
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    Text(verbatim: expression.isEmpty ? String(localized: "Always") : expression)
                        .t3Font(size: 11, design: expression.isEmpty ? .default : .monospaced)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    LucideIcon(.chevronDown, size: 14)
                        .foregroundStyle((expression.isEmpty && !open ? palette.mutedForeground : palette.foreground).opacity(0.6))
                }
            }
            .buttonStyle(KeybindingButtonStyle(kind: expression.isEmpty ? .ghostMuted : .ghost, size: .micro,
                                               pressed: open, hoverable: hoverable || open))
            .accessibilityLabel(Text(verbatim: editLabel))
            .accessibilityValue(Text(verbatim: expression.isEmpty ? String(localized: "Always") : expression))
            .accessibilityIdentifier(identifier)
            .modifier(OpenOnlyPopup(isPresented: $open, placement: .init(side: .bottom, align: .start, sideOffset: 6)) {
                KeybindingWhenEditor(value: value, change: change, validity: validity)
                    .padding(16)
                    .frame(width: 544)
                    .t3PopupSurface()
            })
            .onChange(of: open) { _, open in
                // Closing drops an expression that does not parse and keeps the last valid one.
                if !open { validity(true) }
            }
        }
        .frame(height: 24)
    }
}

/// The condition editor: the expression as text over the same conditions as a tree (WhenExpressionBuilder).
private struct KeybindingWhenEditor: View {
    let value: KeybindingWhen?
    let change: (KeybindingWhen?) -> Void
    let validity: (Bool) -> Void
    @State private var draft: String
    @State private var current: KeybindingWhen?
    @FocusState private var fieldFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(value: KeybindingWhen?, change: @escaping (KeybindingWhen?) -> Void, validity: @escaping (Bool) -> Void) {
        self.value = value
        self.change = change
        self.validity = validity
        _draft = State(initialValue: value?.expression ?? "")
        _current = State(initialValue: value)
    }

    private enum Parse { case valid(KeybindingWhen?), invalid }

    private var parsed: Parse {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .valid(nil) }
        return KeybindingWhen(parsing: trimmed).map { .valid($0) } ?? .invalid
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingWhenEditor.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let parse = parsed
        let unknown: [String] = if case .valid(let node?) = parse {
            node.identifiers.filter { !KeybindingWhen.isKnown($0) }.sorted()
        } else { [] }
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Text("When", comment: "Heading for keybinding conditions")
                    .t3Font(size: 14, weight: .medium)
                    .foregroundStyle(palette.foreground)
                Spacer(minLength: 0)
                HStack(spacing: 8) {
                    addButton("Condition", primary: false, action: addRootCondition)
                    addButton("Group", primary: false, action: addRootGroup)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    TextField("When expression", text: $draft, prompt: Text("Always"))
                        .textFieldStyle(.plain)
                        .t3Font(size: 12, design: .monospaced)
                        .focused($fieldFocused)
                        .onChange(of: draft) { _, text in edited(text) }
                        .accessibilityIdentifier("keybinding-when-expression")
                    if !unknown.isEmpty { UnknownConditionWarning(identifiers: unknown) }
                }
                .modifier(T3FieldChrome(height: 28, focused: fieldFocused))
                if case .invalid = parse {
                    HStack(spacing: 6) {
                        LucideIcon(.circleX, size: 14)
                        Text("Use variables with !, &&, ||, and parentheses.")
                    }
                    .t3Font(size: 11)
                    .foregroundStyle(palette.destructiveForeground)
                    .accessibilityIdentifier("keybinding-when-error")
                }
            }
            ZStack {
                Group {
                    if let current {
                        KeybindingWhenNodeEditor(node: current, depth: 0, change: { set($0) }, remove: { set(nil) })
                    } else {
                        HStack(spacing: 8) {
                            addButton("Condition", primary: true, action: addRootCondition)
                            addButton("Group", primary: false, action: addRootGroup)
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .background(palette.muted.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(palette.border.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        }
                    }
                }
                if case .invalid = parse {
                    Text("Fix the expression above to continue editing visually.")
                        .t3Font(size: 12)
                        .foregroundStyle(palette.destructiveForeground)
                        .multilineTextAlignment(.center)
                        .padding(16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(palette.canvas.opacity(0.75), in: RoundedRectangle(cornerRadius: 8))
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.destructive.opacity(0.3)) }
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func addButton(_ title: String, primary: Bool, action: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("KeybindingWhenEditor.addButton")
        return Button(action: action) {
            HStack(spacing: 6) {
                LucideIcon(.plus, size: 14)
                Text(localized: title)
            }
        }
        .buttonStyle(KeybindingButtonStyle(kind: primary ? .primary : .outline, size: .compact))
    }

    private func edited(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            current = nil
            validity(true)
            change(nil)
        } else if let node = KeybindingWhen(parsing: trimmed) {
            current = node
            validity(true)
            change(node)
        } else {
            validity(false)
        }
    }

    private func set(_ node: KeybindingWhen?) {
        current = node
        draft = node?.expression ?? ""
        validity(true)
        change(node)
    }

    private func addRootCondition() {
        set(current.map { .and($0, WhenTree.defaultCondition) } ?? WhenTree.defaultCondition)
    }

    private func addRootGroup() {
        let group = WhenTree.defaultGroup(.or)
        set(current.map { .and($0, group) } ?? group)
    }
}

/// Tree edits on a `when` clause, as T3 Code's builder makes them.
private enum WhenTree {
    enum Operator: String, Hashable { case and, or }

    static var defaultCondition: KeybindingWhen { .identifier(KeybindingWhen.defaultVariable) }

    static func defaultGroup(_ op: Operator) -> KeybindingWhen {
        build([defaultCondition, .not(defaultCondition)], op) ?? defaultCondition
    }

    /// A variable, or a negated variable.
    static func condition(_ node: KeybindingWhen) -> (identifier: String, negated: Bool)? {
        switch node {
        case .identifier(let name): (name, false)
        case .not(.identifier(let name)): (name, true)
        default: nil
        }
    }

    static func setIdentifier(_ node: KeybindingWhen, _ identifier: String) -> KeybindingWhen {
        guard let parts = condition(node) else { return node }
        return parts.negated ? .not(.identifier(identifier)) : .identifier(identifier)
    }

    static func setNegated(_ node: KeybindingWhen, _ negated: Bool) -> KeybindingWhen {
        guard let parts = condition(node) else { return negated ? .not(node) : node }
        return negated ? .not(.identifier(parts.identifier)) : .identifier(parts.identifier)
    }

    static func children(_ node: KeybindingWhen, _ op: Operator) -> [KeybindingWhen] {
        switch (node, op) {
        case (.and(let left, let right), .and), (.or(let left, let right), .or):
            children(left, op) + children(right, op)
        default:
            [node]
        }
    }

    static func build(_ children: [KeybindingWhen], _ op: Operator) -> KeybindingWhen? {
        guard let first = children.first else { return nil }
        return children.dropFirst().reduce(first) { op == .and ? .and($0, $1) : .or($0, $1) }
    }

    static func removeLabel(_ node: KeybindingWhen, depth: Int) -> String {
        if depth == 0 { return String(localized: "Clear all conditions") }
        if condition(node) != nil { return String(localized: "Remove condition") }
        return String(localized: "Remove group and its conditions")
    }
}

/// One node of the condition tree: a condition row, a negated group, or an and/or group (WhenExpressionNodeEditor).
private struct KeybindingWhenNodeEditor: View {
    let node: KeybindingWhen
    let depth: Int
    let change: (KeybindingWhen) -> Void
    var remove: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("KeybindingWhenNodeEditor.body")
        let palette = T3Palette(colorScheme, t3Themes)
        if let condition = WhenTree.condition(node) {
            HStack(spacing: 8) {
                NotToggle(pressed: condition.negated,
                          label: String(localized: "Negate \(condition.identifier)")) {
                    change(WhenTree.setNegated(node, $0))
                }
                variableSelect(condition.identifier)
                if let remove { removeButton(trailing: false, action: remove) }
            }
            .padding(8)
            .background(palette.canvas.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.border.opacity(0.7)) }
        } else if case .not(let inner) = node {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    NotToggle(pressed: true, label: String(localized: "Negate group")) { pressed in
                        change(pressed ? node : inner)
                    }
                    Spacer(minLength: 0)
                    if let remove { removeButton(trailing: true, action: remove) }
                }
                connected(depth: depth + 1) {
                    KeybindingWhenNodeEditor(node: inner, depth: depth + 1, change: { change(.not($0)) })
                }
            }
            .padding(8)
            .background(depth > 0 ? palette.canvas.opacity(0.5) : palette.muted.opacity(0.2),
                        in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border.opacity(depth > 0 ? 0.5 : 0.7))
            }
        } else {
            group(palette)
        }
    }

    private func group(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("KeybindingWhenNodeEditor.group")
        let op: WhenTree.Operator = if case .or = node { .or } else { .and }
        let children = WhenTree.children(node, op)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                T3Select("Operator", selection: Binding(get: { op }, set: { setOperator($0, children: children, from: op) }),
                         options: [(.and, String(localized: "and", comment: "Logical operator in a when clause")),
                                   (.or, String(localized: "or", comment: "Logical operator in a when clause"))],
                         width: 96, align: .start, verbatim: true)
                addButton("Condition") {
                    if let next = WhenTree.build(children + [WhenTree.defaultCondition], op) { change(next) }
                }
                addButton("Group") {
                    let nested = WhenTree.defaultGroup(op == .and ? .or : .and)
                    if let next = WhenTree.build(children + [nested], op) { change(next) }
                }
                Spacer(minLength: 0)
                if let remove { removeButton(trailing: true, action: remove) }
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(children.enumerated()), id: \.offset) { index, child in
                    connected(depth: depth + 1) {
                        KeybindingWhenNodeEditor(
                            node: child, depth: depth + 1,
                            change: { updated in
                                var next = children
                                next[index] = updated
                                if let built = WhenTree.build(next, op) { change(built) }
                            },
                            remove: {
                                var next = children
                                next.remove(at: index)
                                change(WhenTree.build(next, op) ?? WhenTree.defaultCondition)
                            })
                    }
                }
            }
        }
        .padding(8)
        .background(depth > 0 ? palette.canvas.opacity(0.55) : palette.muted.opacity(0.1),
                    in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border.opacity(depth > 0 ? 0.7 : 0.6)) }
    }

    private func setOperator(_ next: WhenTree.Operator, children: [KeybindingWhen], from current: WhenTree.Operator) {
        guard next != current, let built = WhenTree.build(children, next) else { return }
        change(built)
    }

    /// A child under its parent: 16pt in, with the tree's vertical line and the tick to the child.
    private func connected<Content: View>(depth: Int, @ViewBuilder content: () -> Content) -> some View {
        let _ = DiagnosticActivity.shared.count("KeybindingWhenNodeEditor.connected")
        let palette = T3Palette(colorScheme, t3Themes)
        let line = depth <= 1 ? palette.border : palette.border.opacity(0.7)
        return content()
            .padding(.leading, 16)
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    Rectangle().fill(line).frame(width: 1).frame(maxHeight: .infinity).offset(x: 6)
                    Rectangle().fill(line).frame(width: 10, height: 1).offset(x: 6, y: 16)
                }
                .accessibilityHidden(true)
            }
    }

    private func variableSelect(_ identifier: String) -> some View {
        let _ = DiagnosticActivity.shared.count("KeybindingWhenNodeEditor.variableSelect")
        let known = KeybindingWhen.knownVariables
        let options = known.contains(identifier) ? known : [identifier] + known
        return HStack(spacing: 4) {
            T3Select("Condition", selection: Binding(get: { identifier }, set: { change(WhenTree.setIdentifier(node, $0)) }),
                     options: options.map { ($0, $0) }, width: nil, align: .start, expands: true, verbatim: true)
            if !KeybindingWhen.isKnown(identifier) { UnknownConditionWarning(identifiers: [identifier]) }
        }
        .frame(maxWidth: .infinity)
    }

    private func addButton(_ title: String, action: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("KeybindingWhenNodeEditor.addButton")
        return Button(action: action) {
            HStack(spacing: 6) {
                LucideIcon(.plus, size: 14)
                Text(localized: title)
            }
        }
        .buttonStyle(KeybindingButtonStyle(kind: .outline, size: .compact))
    }

    private func removeButton(trailing: Bool, action: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("KeybindingWhenNodeEditor.removeButton")
        let label = WhenTree.removeLabel(node, depth: depth)
        return Button(action: action) {
            LucideIcon(.minus, size: 14)
        }
        .buttonStyle(KeybindingButtonStyle(kind: .ghost, size: .iconSmall))
        .help(Text(verbatim: label))
        .accessibilityLabel(Text(verbatim: label))
    }
}

/// "Not": an outline toggle that negates a condition or a group.
private struct NotToggle: View {
    let pressed: Bool
    let label: String
    let toggle: (Bool) -> Void

    var body: some View {
        let _ = DiagnosticActivity.shared.count("NotToggle.body")
        Button { toggle(!pressed) } label: {
            Text("Not", comment: "Logical negation toggle")
                .frame(minWidth: 26)
        }
        .buttonStyle(KeybindingButtonStyle(kind: .outline, size: .compact, pressed: pressed))
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityAddTraits(pressed ? .isSelected : [])
    }
}

/// A condition the app does not provide (UnknownWhenVariableWarning).
private struct UnknownConditionWarning: View {
    let identifiers: [String]

    var body: some View {
        let _ = DiagnosticActivity.shared.count("UnknownConditionWarning.body")
        let label = identifiers.count == 1
            ? String(localized: "Unknown condition: \(identifiers[0])")
            : String(localized: "Unknown conditions: \(identifiers.joined(separator: ", "))")
        KeybindingWarningIcon(
            label: label,
            detail: String(localized: "tncode does not recognize this condition yet. It can still be saved, but it may not match unless the app provides it."),
            size: 18)
    }
}

// MARK: Buttons

/// T3 Code's Button variants and sizes this page uses.
private struct KeybindingButtonStyle: ButtonStyle {
    enum Kind { case primary, outline, ghost, ghostMuted }
    enum Size {
        /// h32, 14pt.
        case regular
        /// h28, 14pt.
        case small
        /// h28, 12pt, radius 6.
        case compact
        /// h20, 11pt, radius 4.
        case micro
        /// 32×32.
        case icon
        /// 28×28.
        case iconSmall
    }

    var kind: Kind
    var size: Size
    var pressed = false
    /// False drops the hover fill and its pointer tracking: buttons in rows the pointer is not over need neither,
    /// and tracking every row's buttons makes the long page slow.
    var hoverable = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("KeybindingButtonStyle.makeBody")
        Chrome(configuration: configuration, kind: kind, size: size, pressed: pressed, hoverable: hoverable,
               palette: T3Palette(colorScheme, t3Themes), isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let kind: Kind
        let size: Size
        let pressed: Bool
        let hoverable: Bool
        let palette: T3Palette
        let isEnabled: Bool
        @State private var hovering = false

        private var height: CGFloat {
            switch size {
            case .regular, .icon: 32
            case .small, .compact, .iconSmall: 28
            case .micro: 20
            }
        }

        private var radius: CGFloat {
            switch size {
            case .compact: 6
            case .micro: 4
            default: 8
            }
        }

        private var lit: Bool { (hoverable && hovering && isEnabled) || pressed }

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            if hoverable {
                chrome.onHover { hovering = $0 }
            } else {
                chrome
            }
        }

        private var chrome: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.chrome")
            let shape = RoundedRectangle(cornerRadius: radius)
            let castsShadow = (kind == .outline || kind == .primary) && !palette.isDark
            let needsOpaqueBase = castsShadow && kind == .outline && (pressed || lit)
            return configuration.label
                .t3Font(size: size == .compact ? 12 : size == .micro ? 11 : 14, weight: .medium)
                .lineLimit(1)
                .foregroundStyle(foreground)
                .padding(.horizontal, horizontalPadding)
                .frame(width: size == .icon || size == .iconSmall ? height : nil, height: height)
                .background {
                    if lit || kind == .primary || kind == .outline {
                        T3RoundedSurface(fill: fill, base: needsOpaqueBase ? palette.canvas : nil,
                                         radius: radius, shadowOpacity: castsShadow ? 0.05 : 0)
                    }
                }
                .overlay {
                    if kind == .outline { shape.strokeBorder(palette.outlineBorder) }
                }
                .contentShape(shape)
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .opacity(isEnabled ? 1 : 0.64)
        }

        private var horizontalPadding: CGFloat {
            switch size {
            case .regular: 11
            case .small: 9
            case .compact: 7
            case .micro: 5
            case .icon, .iconSmall: 0
            }
        }

        private var foreground: Color {
            switch kind {
            case .primary: palette.primaryForeground
            case .outline, .ghost: palette.foreground
            case .ghostMuted: lit ? palette.foreground : palette.mutedForeground
            }
        }

        private var fill: Color {
            switch kind {
            case .primary: palette.primary.opacity(lit ? 0.9 : 1)
            case .outline:
                // Toggle's data-pressed: input at 64%, the full input colour in dark mode.
                pressed ? palette.input.opacity(palette.isDark ? 1 : 0.64)
                    : lit ? (palette.isDark ? Color.white.opacity(0.07) : Color(hex: 0xF4F4F5, opacity: 0.5))
                    : palette.outlineFill
            case .ghost, .ghostMuted: lit ? palette.accentFill : .clear
            }
        }
    }
}

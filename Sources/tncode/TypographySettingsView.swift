import AppKit
import Carbon
import SwiftTerm
import SwiftUI

/// Settings → Appearance → Typography (T3 Code's TypographySettings.tsx). Without "Separate fonts" it shows the
/// interface font and one monospace font; with it, the interface, prompt, code and terminal fonts. Each font
/// row has a family picker, a size select and a preview below.
struct TypographySettingsSection: View {
    @ObservedObject var settings: AppearanceSettings
    var settingsFocus: FocusState<SettingsFocus?>.Binding
    @AppStorage(DiffPreferences.wordWrap) private var wordWrap = DiffPreferences.defaultWordWrap
    @Environment(\.settingsDestination) private var destination

    var body: some View {
        let _ = DiagnosticActivity.shared.count("TypographySettingsSection.body")
        SettingsSection("Typography") {
            if settings.typography.separate {
                fontRow(.interface, anchor: .interfaceFont, title: "Interface font",
                        description: "Everything outside code blocks and the terminal.",
                        resetLabel: "Reset interface font to default") { EmptyView() }
                SettingsDivider()
                fontRow(.prompt, anchor: .promptFont, title: "Prompt font",
                        description: "Only the box you write prompts in. Mono works well here.",
                        resetLabel: "Reset prompt font to default") { PromptFontPreview() }
                SettingsDivider()
                fontRow(.code, anchor: .codeFont, title: "Code font", description: "Code blocks, diffs, and file previews.",
                        resetLabel: "Reset code font to default") { CodeFontPreview() }
                SettingsDivider()
                fontRow(.terminal, anchor: .terminalFont, title: "Terminal font",
                        description: "Terminal output, independent from code blocks and diffs.",
                        resetLabel: "Reset terminal font to default") { TerminalFontPreview() }
            } else {
                fontRow(.interface, anchor: .interfaceFont, title: "Interface font",
                        description: "Everything outside code blocks and the terminal.",
                        resetLabel: "Reset interface font to default") { PromptFontPreview() }
                SettingsDivider()
                fontRow(.code, anchor: .codeFont, title: "Monospace font",
                        description: "Code blocks, diffs, file previews, and the terminal.",
                        resetLabel: "Reset monospace font to default") {
                    CodeFontPreview()
                    TerminalFontPreview()
                }
            }
            SettingsDivider()
            SettingsRow("Word wrap", description: "Wrap long lines in code blocks, diffs, and file previews by default.",
                        reset: wordWrap == DiffPreferences.defaultWordWrap ? nil :
                            SettingsResetButton("Reset word wrapping to default", id: "reset-word-wrap") {
                                wordWrap = DiffPreferences.defaultWordWrap
                            }) {
                SettingsSwitch("Wrap code, diffs, and file previews by default", isOn: $wordWrap)
                    .settingsTarget(.wordWrap, focus: settingsFocus)
            }
            SettingsDivider()
            SettingsAdvancedGroup(targets: [.separateFonts, .fontSmoothing]) {
                SettingsRow("Separate fonts",
                            description: "Set the prompt, code, and terminal fonts separately instead of one monospace font.") {
                    SettingsSwitch("Separate fonts", isOn: $settings.typography.separate)
                        .settingsTarget(.separateFonts, focus: settingsFocus)
                }
                SettingsDivider()
                SettingsRow("Font smoothing", description: "Use thinner grayscale text smoothing instead of the macOS default.",
                            reset: settings.fontSmoothing ? nil :
                                SettingsResetButton("Reset font smoothing to default", id: "reset-font-smoothing") {
                                    settings.fontSmoothing = true
                                }) {
                    SettingsSwitch("Font smoothing", isOn: $settings.fontSmoothing)
                        .settingsTarget(.fontSmoothing, focus: settingsFocus)
                }
            }
        }
        // A search for the prompt or terminal font turns on separate fonts, so its row is there to land on.
        .onAppear { showSeparateRow(for: destination?.anchor) }
        .onChange(of: destination) { _, next in showSeparateRow(for: next?.anchor) }
    }

    private func showSeparateRow(for anchor: SettingsAnchor?) {
        if anchor == .promptFont || anchor == .terminalFont { settings.typography.separate = true }
    }

    private func fontRow<Preview: View>(_ role: T3Typography.Role, anchor: SettingsAnchor, title: String,
                                        description: String, resetLabel: String,
                                        @ViewBuilder preview: () -> Preview) -> some View {
        let _ = DiagnosticActivity.shared.count("TypographySettingsSection.fontRow")
        return TypographyFontRow(role: role, anchor: anchor, title: title, description: description, resetLabel: resetLabel,
                          typography: $settings.typography, settingsFocus: settingsFocus, preview: preview())
    }
}

/// FontFamilySettingsRow: the family picker and an "N px" size select; the reset puts back both.
private struct TypographyFontRow<Preview: View>: View {
    let role: T3Typography.Role
    let anchor: SettingsAnchor
    let title: String
    let description: String
    let resetLabel: String
    @Binding var typography: T3Typography
    var settingsFocus: FocusState<SettingsFocus?>.Binding
    let preview: Preview
    /// A proportional family picked for code or the terminal, which was not applied.
    @State private var rejected: String?

    /// What the picker calls the family used when none is set. The prompt follows the interface font.
    private var defaultFamily: String {
        switch role {
        case .interface: T3Typography.defaultSansLabel
        case .prompt: typography.sans.isEmpty ? T3Typography.defaultSansLabel : typography.sans
        case .code, .terminal: T3Typography.defaultCodeLabel
        }
    }

    private var sizeLabel: String {
        switch role {
        case .interface: "Interface font size"
        case .prompt: "Prompt font size"
        case .code: "Code font size"
        case .terminal: "Terminal font size"
        }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("TypographyFontRow.body")
        SettingsRow(title, description: description,
                    reset: typography.isDefault(role) ? nil :
                        SettingsResetButton(resetLabel, id: "reset-\(anchor.rawValue)") {
                            rejected = nil
                            typography.reset(role)
                        }) {
            FontFamilyPicker(title: title, defaultFamily: defaultFamily, selected: typography[keyPath: role.family],
                             pick: pick)
                .settingsTarget(anchor, focus: settingsFocus)
            T3Select(sizeLabel, selection: $typography[dynamicMember: role.size],
                     options: role.sizes.map { ($0, "\($0) px") }, width: 88, verbatim: true,
                     optionIdentifier: { "\(anchor.rawValue)-size-\($0)" })
        } detail: {
            if let rejected {
                VStack(alignment: .leading, spacing: 2) {
                    SettingsMessage(String(localized: "“\(rejected)” isn’t monospace"))
                    SettingsMessage("Code and terminal need a fixed-width font, so the current font was kept.")
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("\(anchor.rawValue)-not-monospace")
            }
            preview
        }
    }

    /// Code and the terminal keep their family when a proportional one is picked, and say why.
    private func pick(_ family: String) {
        if !family.isEmpty, role.requiresMonospace, !T3Typography.isMonospaced(family) {
            rejected = family
            return
        }
        rejected = nil
        typography[keyPath: role.family] = family
    }
}


// MARK: Family picker

/// FontFamilyPicker.tsx: a select-style trigger naming the family, opening a searchable list of the default
/// and every installed family, each drawn in its own face.
struct FontFamilyPicker: View {
    let title: String
    /// The family used when none is set, which the list's first row stands for.
    let defaultFamily: String
    /// The chosen family; empty is the default.
    let selected: String
    /// Called with the picked family, "" for the default.
    let pick: (String) -> Void
    @State private var open = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FontFamilyPicker.body")
        Button { open.toggle() } label: {
            T3SelectTrigger(width: 176, open: open) {
                Text(verbatim: selected.isEmpty ? defaultFamily : selected)
            }
        }
        .buttonStyle(.plain)
        .t3Popup(isPresented: $open, placement: T3PopupPlacement(align: .end)) {
            FontFamilyMenu(defaultFamily: defaultFamily, selected: selected, dismiss: { open = false }) { family in
                open = false
                pick(family)
            }
        }
        .accessibilityLabel(Text("\(NSLocalizedString(title, comment: "")) family"))
        .accessibilityValue(Text(verbatim: selected.isEmpty ? defaultFamily : selected))
    }
}

/// The picker's popup (`ComboboxPopup`, 288pt wide): a search field over a list at most 288pt tall. With no
/// search the default family comes first, marked "default". The chosen family has a check.
private struct FontFamilyMenu: View {
    let defaultFamily: String
    let selected: String
    let dismiss: () -> Void
    let pick: (String) -> Void
    @State private var query = ""
    @State private var highlighted: Int? = 0
    @State private var listHeight: CGFloat = 288
    @FocusState private var searching: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    /// Family names; "" is the default row.
    private var items: [String] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        if needle.isEmpty { return [""] + T3Typography.installedFamilies }
        return T3Typography.installedFamilies.filter { $0.localizedCaseInsensitiveContains(needle) }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FontFamilyMenu.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let items = items
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                LucideIcon(.search, size: 16).foregroundStyle(palette.mutedForeground.opacity(0.55))
                TextField(text: $query, prompt: Text("Search fonts…")) { Text("Search fonts…") }
                    .textFieldStyle(.plain)
                    .labelsHidden()
                    .t3Font(size: 14)
                    .foregroundStyle(palette.foreground)
                    .focused($searching)
                    .accessibilityIdentifier("font-family-search")
            }
            .frame(height: 26)
            .padding(.bottom, 6)
            .overlay(alignment: .bottom) {
                Rectangle().fill(searching ? palette.ring : palette.border.opacity(0.7)).frame(height: 1)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            if items.isEmpty {
                Text("No fonts found.")
                    .t3Font(size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(maxWidth: .infinity)
                    .padding(8)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element) { index, family in
                                row(family, index: index, palette: palette)
                            }
                        }
                        .padding(4)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = min($0, 288) }
                    }
                    .frame(height: listHeight)
                    .onChange(of: highlighted) { _, index in
                        if let index, items.indices.contains(index) { reader.scrollTo(items[index]) }
                    }
                }
            }
        }
        .frame(width: 288, alignment: .leading)
        .t3PopupSurface()
        .onChange(of: query) { _, _ in highlighted = 0 }
        .task { searching = true }
        .background {
            WindowKeyMonitor(handle: handleKey)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("font-family-menu")
    }

    private func row(_ family: String, index: Int, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("FontFamilyMenu.row")
        let isDefault = family.isEmpty
        let shown = isDefault ? defaultFamily : family
        let chosen = family == selected
        return Button { pick(family) } label: {
            HStack(spacing: 8) {
                FontFamilyName(family: shown)
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    if isDefault {
                        Text("default")
                            .t3Font(size: 10)
                            .foregroundStyle(palette.mutedForeground.opacity(0.6))
                    }
                    if chosen {
                        LucideIcon(.check, size: 14).foregroundStyle(palette.mutedForeground)
                    }
                }
            }
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(minHeight: 28)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(highlighted == index ? palette.itemHighlight : chosen ? palette.itemSelected : .clear,
                        in: RoundedRectangle(cornerRadius: 4))
            .contentShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { highlighted = index } else if highlighted == index { highlighted = nil }
        }
        .accessibilityLabel(Text(verbatim: shown))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("font-family-\(isDefault ? "default" : family)")
        .id(family)
    }

    private func handleKey(_ event: NSEvent, in window: NSWindow) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        guard modifiers.isEmpty else { return false }
        if (window.firstResponder as? NSTextInputClient)?.hasMarkedText() == true { return false }
        let items = items
        switch Int(event.keyCode) {
        case kVK_DownArrow:
            guard !items.isEmpty else { return true }
            highlighted = min((highlighted ?? -1) + 1, items.count - 1)
        case kVK_UpArrow:
            guard !items.isEmpty else { return true }
            highlighted = max((highlighted ?? items.count) - 1, 0)
        case kVK_PageDown:
            if !items.isEmpty { highlighted = items.count - 1 }
        case kVK_PageUp:
            if !items.isEmpty { highlighted = 0 }
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if !event.isARepeat, let highlighted, items.indices.contains(highlighted) { pick(items[highlighted]) }
        case kVK_Tab:
            dismiss()
        default:
            return false
        }
        return true
    }
}

/// A family's name in 14pt of that family (the defaults "SF Pro" and "SF Mono" are the system faces).
private struct FontFamilyName: View {
    let family: String
    @Environment(\.t3Typography) private var typography

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FontFamilyName.body")
        let size = 14 * typography.scale
        let font = switch family {
        case T3Typography.defaultSansLabel: T3Typography.font(family: "", size: size, weight: .regular, design: .default)
        case T3Typography.defaultCodeLabel: T3Typography.font(family: "", size: size, weight: .regular, design: .monospaced)
        default: T3Typography.font(family: family, size: size, weight: .regular, design: .default)
        }
        Text(verbatim: family)
            .font(font)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

// MARK: Previews

/// PromptFontPreview: an editable prompt in the composer's font, in a bordered box at most 168pt tall.
private struct PromptFontPreview: View {
    @State private var prompt = "Use $frontend-design to fix the flaky test in "
        + "[surface.test.ts](apps/web/src/terminal/ghostty/surface.test.ts) and align the header with "
        + "[SettingsPanels.tsx](apps/web/src/components/settings/SettingsPanels.tsx) before shipping."
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.t3Typography) private var typography

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PromptFontPreview.body")
        let palette = T3Palette(colorScheme, t3Themes)
        TextField("", text: $prompt, axis: .vertical)
            .textFieldStyle(.plain)
            .labelsHidden()
            .font(Font(typography.promptNSFont as CTFont))
            .foregroundStyle(palette.foreground)
            .lineLimit(1...7)
            .frame(maxWidth: .infinity, maxHeight: 168, alignment: .topLeading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.canvas, in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border) }
            .padding(.top, 4)
            .padding(.bottom, 8)
            .accessibilityLabel(Text("Prompt font preview"))
            .accessibilityIdentifier("prompt-font-preview")
    }
}

/// CodeFontPreview: a short unified diff in the code font, coloured like the Changes panel's diffs.
private struct CodeFontPreview: View {
    private static let patch = [
        "diff --git a/src/formatUser.ts b/src/formatUser.ts",
        "--- a/src/formatUser.ts",
        "+++ b/src/formatUser.ts",
        "@@ -1,3 +1,3 @@",
        " export function formatUser(user: User) {",
        "-  return user.name.toUpperCase();",
        "+  return `${user.name} <${user.email}>`; // 0O 1lI",
        " }",
    ]
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("CodeFontPreview.body")
        let palette = T3Palette(colorScheme, t3Themes)
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(Self.patch.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .t3CodeFont()
                        .foregroundStyle(color(line.first))
                        .fixedSize()
                }
            }
            .padding(9)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.codeBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.codeBorder) }
        .padding(.top, 4)
        .padding(.bottom, 8)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Code font preview"))
        .accessibilityIdentifier("code-font-preview")
    }

    private func color(_ prefix: Character?) -> SwiftUI.Color {
        switch prefix {
        case "+": .green
        case "-": .red
        case "@": .secondary
        default: .primary
        }
    }
}

/// TerminalFontPreview: a terminal showing a dev server's output in the terminal font, as tall as its rows.
/// Typing echoes on its prompt line.
private struct TerminalFontPreview: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.t3Typography) private var typography

    var body: some View {
        let _ = DiagnosticActivity.shared.count("TerminalFontPreview.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let font = typography.terminalNSFont
        TerminalPreviewHost(font: font)
            .frame(height: TerminalPreviewHost.height(for: font))
            .padding(1)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border) }
            .padding(.top, 4)
            .padding(.bottom, 8)
            .accessibilityLabel(Text("Terminal font preview"))
            .accessibilityIdentifier("terminal-font-preview")
    }
}

private struct TerminalPreviewHost: NSViewRepresentable {
    let font: NSFont

    private static let prompt = "\u{1b}[1;32m→\u{1b}[0m \u{1b}[1;36mt3code\u{1b}[0m \u{1b}[1;34mgit:(\u{1b}[1;31mmain"
        + "\u{1b}[1;34m)\u{1b}[0m \u{1b}[1;33m✗\u{1b}[0m "
    private static let transcript = [
        prompt + "vpr dev",
        "",
        "  \u{1b}[1;32mVITE\u{1b}[0m \u{1b}[32mv7.1.1\u{1b}[0m  \u{1b}[2mready in\u{1b}[0m \u{1b}[1m1.24s\u{1b}[0m",
        "",
        "  \u{1b}[32m→\u{1b}[0m  \u{1b}[2mLocal:\u{1b}[0m    \u{1b}[4;36mhttp://127.0.0.1:5173/\u{1b}[0m",
        "  \u{1b}[32m→\u{1b}[0m  \u{1b}[2mNetwork:\u{1b}[0m  \u{1b}[4;36mhttp://192.168.1.24:5173/\u{1b}[0m",
        "",
        "  \u{1b}[32m✓ 85 passed\u{1b}[0m   \u{1b}[33m△ 2 warnings\u{1b}[0m   \u{1b}[31m✗ 0 failed\u{1b}[0m",
        "",
        "  \u{1b}[42;30m READY \u{1b}[0m \u{1b}[2mwatching for changes, press\u{1b}[0m \u{1b}[1mq\u{1b}[0m \u{1b}[2mto quit\u{1b}[0m",
        "",
        prompt,
    ]

    /// Every transcript row at SwiftTerm's cell height (ascent, descent and leading, rounded up).
    static func height(for font: NSFont) -> CGFloat {
        let cell = ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font))
        return CGFloat(transcript.count) * cell
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> TerminalView {
        DiagnosticActivity.shared.count("TerminalPreviewHost.makeNSView")
        let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 480, height: Self.height(for: font)))
        view.font = font
        view.terminalDelegate = context.coordinator
        view.feed(text: Self.transcript.joined(separator: "\r\n"))
        context.coordinator.view = view
        return view
    }

    func updateNSView(_ view: TerminalView, context: Context) {
        DiagnosticActivity.shared.count("TerminalPreviewHost.updateNSView")
        if view.font != font { view.font = font }
    }

    static func dismantleNSView(_ view: TerminalView, coordinator: Coordinator) {
        DiagnosticActivity.shared.count("TerminalPreviewHost.dismantleNSView")
        view.terminalDelegate = nil
    }

    /// Echoes what is typed on the last prompt line: Return starts a new prompt, Delete removes a character.
    final class Coordinator: NSObject, TerminalViewDelegate {
        weak var view: TerminalView?
        private var lineLength = 0

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            let text = String(decoding: data, as: UTF8.self)
            if text == "\r" {
                source.feed(text: "\r\n" + TerminalPreviewHost.prompt)
                lineLength = 0
            } else if text == "\u{7f}" || text == "\u{8}" {
                if lineLength > 0 {
                    source.feed(text: "\u{8} \u{8}")
                    lineLength -= 1
                }
            } else if !text.hasPrefix("\u{1b}") {
                let printable = text.filter { $0 >= " " && $0 != "\u{7f}" }
                guard !printable.isEmpty else { return }
                source.feed(text: printable)
                lineLength += printable.count
            }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}

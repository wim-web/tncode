import SwiftUI

/// The scheduled task editor's Destination field (T3 Code's ScheduledTaskDestinationPicker): how runs post, the
/// thread they post into, and what that means for the next run.
struct AutomationDestinationField: View {
    let threads: [Conversation]
    @Binding var mode: AutomationThreadMode
    /// The bound thread; nil for a new thread each run, or for one the first run starts.
    let bound: Conversation?
    let choose: (Conversation?) -> Void
    @State private var open = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("AutomationDestinationField.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(alignment: .leading, spacing: 6) {
            Text("Destination")
            T3Select("Destination", selection: $mode,
                     options: AutomationThreadMode.allCases.map { ($0, $0.title) }, width: nil, align: .start,
                     expands: true, verbatim: true)
            if mode != .newThread {
                Button { open.toggle() } label: {
                    T3SelectTrigger(height: 28, expands: true, open: open) {
                        HStack(spacing: 6) {
                            LucideIcon(.messageSquare, size: 14).foregroundStyle(palette.mutedForeground)
                            Text(verbatim: threadLabel).truncationMode(.tail)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Destination thread"))
                .accessibilityValue(Text(verbatim: threadLabel))
                .accessibilityIdentifier("scheduled-task-destination-thread")
                .t3Popup(isPresented: $open, placement: T3PopupPlacement(align: .start)) {
                    AutomationThreadPicker(threads: threads, current: bound) { choice in
                        open = false
                        if let choice { choose(choice) }
                    }
                    .t3PopupSurface()
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: help)
                if mode != .newThread { Text("Deleting the thread also deletes this task.") }
            }
            .foregroundStyle(palette.mutedForeground)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var threadLabel: String {
        guard let bound else { return String(localized: "Started by the first run") }
        return bound.displayTitle.isEmpty ? String(localized: "Untitled thread") : bound.displayTitle
    }

    /// T3 Code's help line for each mode. tncode's editor has no workspace or model fields, so a thread the first run
    /// starts works in the project folder with the default model.
    private var help: String {
        switch (mode, bound == nil) {
        case (.newThread, _):
            String(localized: "Each run starts a new thread in the project folder with the default model.")
        case (.continue, true):
            String(localized: "The first run starts a thread in the project folder with the default model. Later runs continue that conversation.")
        case (.freshSession, true):
            String(localized: "The first run starts a thread in the project folder with the default model. Later runs post there, each in a fresh session without earlier runs' context.")
        case (.continue, false):
            String(localized: "Each run continues this conversation, in its workspace and with its current model.")
        case (.freshSession, false):
            String(localized: "Each run starts a fresh session in this thread, without earlier runs' context.")
        }
    }
}

/// The destination combobox's popup: 320pt wide, a search field, then New thread each run, the bound thread and the
/// project's other threads, most recently active first, in a list up to 288pt tall.
struct AutomationThreadPicker: View {
    enum Row: Hashable {
        case newThread
        case thread(UUID)
    }

    let threads: [Conversation]
    let current: Conversation?
    /// Nil dismisses; `.some(nil)` asks for a new thread each run.
    let finish: (Conversation??) -> Void

    @State private var query = ""
    @State private var highlight: Row?
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.keybindings) private var keybindings

    private static let rowHeight: CGFloat = 28

    private var rows: [Row] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = { (thread: Conversation) in term.isEmpty || thread.displayTitle.localizedStandardContains(term) }
        var rows: [Row] = term.isEmpty ? [.newThread] : []
        if let current, matches(current) { rows.append(.thread(current.id)) }
        rows += threads.filter { $0.id != current?.id && matches($0) }.map { .thread($0.id) }
        return rows
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("AutomationThreadPicker.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let rows = rows
        let selected = highlight.flatMap { rows.contains($0) ? $0 : nil } ?? rows.first
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                LucideIcon(.search, size: 16).foregroundStyle(palette.mutedForeground.opacity(0.55))
                TextField("Search all threads...", text: Binding(get: { query }, set: { value in
                    if query != value { highlight = nil }
                    query = value
                }))
                .textFieldStyle(.plain)
                .t3Font(size: 14)
                .focused($searchFocused)
                .accessibilityLabel("Search threads")
                .onSubmit { if let selected { choose(selected) } }
                .submitScope()
            }
            .frame(height: 26)
            .padding(.bottom, 6)
            .overlay(alignment: .bottom) {
                Rectangle().fill(searchFocused ? palette.ring : palette.border.opacity(0.7)).frame(height: 1)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            if rows.isEmpty {
                Text("No threads found.")
                    .t3Font(size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(maxWidth: .infinity)
                    .padding(8)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(rows, id: \.self) { row in
                                self.row(row, selected: selected, palette: palette).id(row)
                            }
                        }
                        .padding(4)
                    }
                    .scrollIndicators(.never)
                    .frame(height: min(288, CGFloat(rows.count) * Self.rowHeight + 8))
                    .onChange(of: selected) { _, value in
                        if let value { reader.scrollTo(value) }
                    }
                }
            }
        }
        .frame(width: 320)
        .accessibilityElement(children: .contain)
        .defaultFocus($searchFocused, true)
        .onAppear { searchFocused = true }
        .background {
            WindowKeyMonitor(includesPopoverFieldEditor: true) { event, window in
                guard (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
                      let key = CommandPaletteSession.Key(event, keybindings: keybindings) else { return false }
                if key == .escape {
                    if !event.isARepeat { finish(nil) }
                    return true
                }
                guard searchFocused else { return false }
                let rows = self.rows
                let current = highlight.flatMap { rows.contains($0) ? $0 : nil } ?? rows.first
                switch key {
                case .up, .down:
                    if let current, let index = rows.firstIndex(of: current) {
                        highlight = rows[(index + (key == .up ? -1 : 1) + rows.count) % rows.count]
                    }
                    return true
                case .select:
                    if !event.isARepeat, let current { choose(current) }
                    return true
                default:
                    return false
                }
            }
        }
    }

    private func choose(_ row: Row) {
        switch row {
        case .newThread: finish(.some(nil))
        case .thread(let id): finish(.some(threads.first { $0.id == id } ?? current))
        }
    }

    private func title(_ row: Row) -> String {
        switch row {
        case .newThread: return String(localized: "New thread each run")
        case .thread(let id):
            let title = (threads.first { $0.id == id } ?? current)?.displayTitle ?? ""
            return title.isEmpty ? String(localized: "Untitled thread") : title
        }
    }

    private func row(_ row: Row, selected: Row?, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("AutomationThreadPicker.row")
        let isCurrent: Bool = if case .thread(let id) = row { id == current?.id } else { current == nil }
        let fill: Color = row == selected ? palette.itemHighlight : isCurrent ? palette.itemSelected : .clear
        return Button { choose(row) } label: {
            Text(verbatim: title(row))
                .lineLimit(1)
                .t3Font(size: 14)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .onHover { if $0 { highlight = row } }
        .background(fill, in: RoundedRectangle(cornerRadius: 4))
    }
}

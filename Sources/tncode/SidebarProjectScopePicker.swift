import Carbon
import SwiftUI

struct SidebarProjectScopePicker<ProjectMenu: View>: View {
    @ObservedObject var model: WorkspaceModel
    var availableHeight: CGFloat = 368
    let dismiss: () -> Void
    @ViewBuilder let projectMenu: (Project) -> ProjectMenu

    @State private var order: [UUID] = []
    @State private var query = ""
    @State private var highlight: Choice?
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    private enum Choice: Hashable {
        case add, all
        case project(UUID)
    }

    private var results: (matches: [Project], choices: [Choice]) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let projects = model.sidebarProjectGroups
        let ranks = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        let matches = projects.filter { term.isEmpty || $0.displayTitle.localizedStandardContains(term) }.sorted {
            ranks[$0.id, default: order.count] < ranks[$1.id, default: order.count]
        }
        let choices = (term.isEmpty ? [Choice.add, .all] : []) + matches.map { Choice.project($0.id) }
        return (matches, choices)
    }

    var body: some View {
        let (matches, choices) = results
        let active = activeChoice(in: choices)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(palette.mutedForeground.opacity(0.55))
                    .frame(width: 16)
                    .accessibilityHidden(true)
                SidebarProjectSearch(text: Binding(get: { query }, set: { value in
                    if value != query { highlight = nil }
                    query = value
                }), handleKey: handleKey)
                    .frame(maxWidth: .infinity)
                    .focused($searchFocused)
                    .accessibilityIdentifier("project-filter-search")
            }
            .frame(height: 26)
            .padding(.bottom, 6)
            .overlay(alignment: .bottom) {
                Rectangle().fill(searchFocused ? palette.ring : palette.border.opacity(0.7)).frame(height: 1)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            if choices.isEmpty {
                Text("No matching projects.")
                    .font(.system(size: 14))
                    .foregroundStyle(palette.mutedForeground)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .accessibilityIdentifier("project-filter-no-results")
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 0) {
                            if choices.first == .add {
                                scopeRow(.add, active: active) {
                                    actionButton(.add, title: "Add project", icon: "folder.badge.plus",
                                                 id: "project-filter-add")
                                        .disabled(model.blocksLeavingThread)
                                }
                                scopeRow(.all, active: active) {
                                    actionButton(.all, title: "All projects", icon: "folder", id: "project-filter-all")
                                }
                            }
                            ForEach(matches) { project in
                                let choice = Choice.project(project.id)
                                scopeRow(choice, active: active) {
                                    SidebarProjectScopeRow(
                                        project: project,
                                        setIncluded: { included in model.updateSidebarScope {
                                            $0.setSelected(project.id, included)
                                        } },
                                        selectOnly: { select(choice) },
                                        togglePin: { model.setProjectPinned(project.id, pinned: project.pinned != true) },
                                        highlighted: active == choice,
                                        openSettings: project.isScratch ? nil : {
                                            dismiss()
                                            model.openSettings(.project, projectID: project.id)
                                        }
                                    )
                                    .contextMenu { projectMenu(project) }
                                }
                            }
                        }
                        .padding(4)
                    }
                    .frame(height: min(max(0, availableHeight - 42), CGFloat(choices.count * 32 + 8)))
                    .onChange(of: active) { _, choice in
                        if let choice { reader.scrollTo(choice) }
                    }
                }
            }
        }
        .foregroundStyle(palette.foreground)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
        .background(palette.dropdownGlass, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.dropdownBorder).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.24), radius: 14, y: 6)
        .onExitCommand(perform: dismiss)
        .defaultFocus($searchFocused, true)
        .onAppear {
            order = model.sidebarProjectGroups.map(\.id)
            searchFocused = true
        }
    }

    private func scopeRow<Content: View>(_ choice: Choice, active: Choice?,
                                         @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(height: 32)
            .background(active == choice ? palette.itemHighlight : .clear, in: RoundedRectangle(cornerRadius: 4))
            .onHover { inside in
                if inside { highlight = choice }
            }
            .id(choice)
    }

    private func actionButton(_ choice: Choice, title: LocalizedStringKey, icon: String, id: String) -> some View {
        let selected = choice == .all && model.sidebarProjectFilter.selection.isEmpty
        return Button { select(choice) } label: {
            HStack(spacing: 8) {
                SidebarScopeIcon(selected: selected) {
                    Image(systemName: icon).font(.system(size: 14)).foregroundStyle(palette.mutedForeground)
                }
                Text(title).font(.system(size: 14))
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    private func select(_ choice: Choice) {
        switch choice {
        case .add:
            guard !model.blocksLeavingThread else { return }
            dismiss()
            model.openFolder()
        case .all:
            model.updateSidebarScope { $0.clear() }
            dismiss()
        case .project(let id):
            model.updateSidebarScope { $0.selectOnly(id) }
            dismiss()
        }
    }

    private func activeChoice(in choices: [Choice]) -> Choice? {
        if let highlight, choices.contains(highlight) { return highlight }
        return choices.first
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "p",
           case .project(let id)? = activeChoice(in: results.choices),
           let project = model.sidebarProjectGroups.first(where: { $0.id == id }) {
            if !event.isARepeat { model.setProjectPinned(id, pinned: project.pinned != true) }
            return true
        }
        switch Int(event.keyCode) {
        case kVK_UpArrow, kVK_DownArrow:
            guard modifiers.isEmpty else { return false }
            let choices = results.choices
            if let active = activeChoice(in: choices), let index = choices.firstIndex(of: active) {
                let offset = event.keyCode == kVK_UpArrow ? -1 : 1
                highlight = choices[(index + offset + choices.count) % choices.count]
            }
        case kVK_Return, kVK_ANSI_KeypadEnter:
            guard modifiers.isEmpty || modifiers == .shift else { return false }
            guard !event.isARepeat, let active = activeChoice(in: results.choices) else { return true }
            if modifiers.isEmpty {
                select(active)
            } else if case .project(let id) = active {
                model.updateSidebarScope { $0.setSelected(id, !$0.selection.contains(id)) }
            }
        case kVK_Escape where modifiers.isEmpty:
            if !event.isARepeat { dismiss() }
        default:
            return false
        }
        return true
    }
}

private struct SidebarProjectSearch: NSViewRepresentable {
    @Binding var text: String

    let handleKey: (NSEvent) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 14)
        field.placeholderString = String(localized: "Search projects...")
        field.setAccessibilityLabel(String(localized: "Search projects"))
        let coordinator = context.coordinator
        field.delegate = coordinator
        coordinator.monitor = WindowKeyMonitor.observeKeys(in: field, includesPopoverFieldEditor: false) {
            [weak field, weak coordinator] event, window in
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
                  editor.window === window, field?.currentEditor() === editor, !editor.hasMarkedText() else { return false }
            return coordinator?.search.handleKey(event) == true
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.search = self
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var search: SidebarProjectSearch
        var monitor: Any?

        init(_ search: SidebarProjectSearch) { self.search = search }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { search.text = field.stringValue }
        }
    }
}

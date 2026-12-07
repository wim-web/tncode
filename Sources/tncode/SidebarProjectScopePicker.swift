import Carbon
import SwiftUI

struct SidebarProjectScopePicker: View {
    @ObservedObject var model: WorkspaceModel
    var availableHeight: CGFloat = 368
    let dismiss: () -> Void

    @State private var order: [UUID] = []
    @State private var query = ""
    @State private var highlight: Choice?
    @State private var editingGroupID: UUID?
    /// The group Create group just made; its editor starts with an empty name field to type into.
    @State private var newGroupID: UUID?
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.keybindings) private var keybindings

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    private enum Choice: Hashable {
        case all
        case group(UUID)
        case newGroup
        case project(UUID)
    }

    private struct Results {
        let groups: [ProjectGroup]
        /// The group rows and Create group, under their heading.
        let groupChoices: [Choice]
        let matches: [Project]
        let choices: [Choice]
        var labelCount: Int { groupChoices.isEmpty ? 0 : matches.isEmpty ? 1 : 2 }
    }

    private var results: Results {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let projects = model.sidebarProjectGroups
        let ranks = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        let matches = projects.filter { term.isEmpty || $0.displayTitle.localizedStandardContains(term) }.sorted {
            ranks[$0.id, default: order.count] < ranks[$1.id, default: order.count]
        }
        let groups = model.projectGroups.filter { term.isEmpty || $0.name.localizedStandardContains(term) }
        let groupChoices = groups.map { Choice.group($0.id) } + (term.isEmpty ? [.newGroup] : [])
        let choices = (term.isEmpty ? [Choice.all] : []) + groupChoices + matches.map { Choice.project($0.id) }
        return Results(groups: groups, groupChoices: groupChoices, matches: matches, choices: choices)
    }

    private var editingGroup: ProjectGroup? {
        editingGroupID.flatMap { id in model.projectGroups.first { $0.id == id } }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarProjectScopePicker.body")
        Group {
            if let group = editingGroup {
                SidebarProjectGroupEditor(model: model, group: group, isNew: group.id == newGroupID,
                                          availableHeight: availableHeight, back: closeEditor)
            } else {
                list
            }
        }
        .foregroundStyle(palette.foreground)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
        .background(palette.dropdownGlass, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.dropdownBorder).allowsHitTesting(false) }
        .shadow(color: .black.opacity(0.24), radius: 14, y: 6)
        .onExitCommand {
            if editingGroup != nil { closeEditor() } else { dismiss() }
        }
        .defaultFocus($searchFocused, true)
        .onAppear {
            order = model.sidebarProjectGroups.map(\.id)
            searchFocused = true
        }
    }

    private var list: some View {
        let _ = DiagnosticActivity.shared.count("SidebarProjectScopePicker.list")
        let results = results
        let active = activeChoice(in: results.choices)
        return VStack(alignment: .leading, spacing: 0) {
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
            if results.choices.isEmpty {
                Text("No matching projects.")
                    .t3Font(size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(maxWidth: .infinity, minHeight: 32)
                    .accessibilityIdentifier("project-filter-no-results")
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 0) {
                            if results.choices.first == .all {
                                scopeRow(.all, active: active) {
                                    actionButton(.all, title: "All projects", icon: "folder", id: "project-filter-all")
                                }
                            }
                            if !results.groupChoices.isEmpty {
                                sectionLabel("Groups")
                                ForEach(results.groups) { group in
                                    let choice = Choice.group(group.id)
                                    scopeRow(choice, active: active) {
                                        groupRow(group, highlighted: active == choice)
                                    }
                                }
                                if results.groupChoices.last == .newGroup {
                                    scopeRow(.newGroup, active: active) { newGroupButton }
                                }
                                if !results.matches.isEmpty { sectionLabel("Projects") }
                            }
                            ForEach(results.matches) { project in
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
                                }
                            }
                        }
                        .padding(4)
                    }
                    .frame(height: min(max(0, availableHeight - 42),
                                       CGFloat(results.choices.count * 32 + results.labelCount * 24 + 8)))
                    .onChange(of: active) { _, choice in
                        if let choice { reader.scrollTo(choice) }
                    }
                }
            }
        }
    }

    private func sectionLabel(_ title: LocalizedStringKey) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarProjectScopePicker.sectionLabel")
        return Text(title)
            .t3Font(size: 12, weight: .medium)
            .foregroundStyle(palette.mutedForeground)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .frame(maxWidth: .infinity, minHeight: 24, maxHeight: 24, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    private func scopeRow<Content: View>(_ choice: Choice, active: Choice?,
                                         @ViewBuilder content: () -> Content) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarProjectScopePicker.scopeRow")
        return content()
            .frame(height: 32)
            .background(active == choice ? palette.itemHighlight : .clear, in: RoundedRectangle(cornerRadius: 4))
            .onHover { inside in
                if inside { highlight = choice }
            }
            .id(choice)
    }

    private func actionButton(_ choice: Choice, title: LocalizedStringKey, icon: String, id: String) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarProjectScopePicker.actionButton")
        let selected = choice == .all && model.sidebarProjectFilter.selection.isEmpty
        return Button { select(choice) } label: {
            HStack(spacing: 8) {
                SidebarScopeIcon(selected: selected) {
                    Image(systemName: icon).t3Font(size: 14).foregroundStyle(palette.mutedForeground)
                }
                Text(title).t3Font(size: 14)
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    /// A group: a click shows its projects, the pencil or a right-click edits it. One with no projects to show
    /// opens for editing instead.
    private func groupRow(_ group: ProjectGroup, highlighted: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarProjectScopePicker.groupRow")
        let count = model.projectGroupMembers(group).count
        let selected = model.activeProjectGroup?.id == group.id
        return ZStack(alignment: .trailing) {
            Button { select(.group(group.id)) } label: {
                HStack(spacing: 8) {
                    SidebarScopeIcon(selected: selected) {
                        LucideIcon(.layers, size: 14).foregroundStyle(palette.mutedForeground)
                    }
                    Text(verbatim: group.name).t3Font(size: 14).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(count.formatted())
                        .t3Font(size: 12)
                        .monospacedDigit()
                        .foregroundStyle(palette.mutedForeground)
                }
                .opacity(count == 0 ? 0.55 : 1)
                .padding(.horizontal, 8)
                .padding(.trailing, highlighted ? 28 : 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay { RightClickAction { edit(group.id) } }
            .accessibilityIdentifier("project-filter-group-\(group.id)")
            .accessibilityValue(Text("\(count) projects"))
            .accessibilityAddTraits(selected ? .isSelected : [])
            if highlighted {
                Button { edit(group.id) } label: { LucideIcon(.pencil, size: 14) }
                    .buttonStyle(T3IconButtonStyle(size: 24))
                    .help("Edit \(group.name)")
                    .accessibilityLabel("Edit \(group.name)")
                    .accessibilityIdentifier("project-filter-edit-group-\(group.id)")
                    .padding(.trailing, 8)
            }
        }
    }

    /// Picked projects not yet named by a group become the new group's projects.
    private var savesSelectionAsGroup: Bool {
        !model.sidebarProjectFilter.selection.isEmpty && model.activeProjectGroup == nil
    }

    private var newGroupButton: some View {
        let _ = DiagnosticActivity.shared.count("SidebarProjectScopePicker.newGroupButton")
        let count = model.sidebarProjectFilter.selection.count
        return Button { select(.newGroup) } label: {
            HStack(spacing: 8) {
                Image(systemName: "plus")
                    .t3Font(size: 12)
                    .frame(width: 16, height: 16)
                    .accessibilityHidden(true)
                Group {
                    if savesSelectionAsGroup {
                        Text("Save \(count) selected as a group…")
                    } else {
                        Text("Create group…")
                    }
                }
                .t3Font(size: 14)
                .lineLimit(1)
            }
            .foregroundStyle(palette.mutedForeground)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("project-filter-new-group")
    }

    private func edit(_ id: UUID) {
        highlight = nil
        editingGroupID = id
    }

    private func closeEditor() {
        editingGroupID = nil
        newGroupID = nil
        highlight = nil
        // The search field is made again for the list; focus it once it is back.
        DispatchQueue.main.async { searchFocused = true }
    }

    private func select(_ choice: Choice) {
        switch choice {
        case .all:
            model.updateSidebarScope { $0.clear() }
            dismiss()
        case .group(let id):
            guard let group = model.projectGroups.first(where: { $0.id == id }) else { return }
            if model.projectGroupMembers(group).isEmpty {
                edit(id)
            } else {
                model.showProjectGroup(id)
                dismiss()
            }
        case .newGroup:
            let selection = savesSelectionAsGroup ? model.sidebarProjectFilter.selection : []
            if let id = model.createProjectGroup(with: selection) {
                newGroupID = id
                edit(id)
            }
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
        if keybindings.command(for: event, in: CommandPaletteSession.Key.keybindingContext) == .threadPin,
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

/// Names a project group and chooses its projects. Every change is saved as it is made, like T3 Code's settings;
/// a blank name keeps the old one, so a new group's field starts empty over its given name.
private struct SidebarProjectGroupEditor: View {
    @ObservedObject var model: WorkspaceModel
    let group: ProjectGroup
    let availableHeight: CGFloat
    let back: () -> Void

    @State private var name: String
    @State private var hovered: UUID?
    @FocusState private var nameFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    init(model: WorkspaceModel, group: ProjectGroup, isNew: Bool, availableHeight: CGFloat,
         back: @escaping () -> Void) {
        self.model = model
        self.group = group
        self.availableHeight = availableHeight
        self.back = back
        _name = State(initialValue: isNew ? "" : group.name)
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarProjectGroupEditor.body")
        let projects = model.sidebarProjectGroups
        let count = model.projectGroupMembers(group).count
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Button(action: finish) { LucideIcon(.chevronLeft, size: 14) }
                    .buttonStyle(T3IconButtonStyle(size: 24))
                    .help("Back")
                    .accessibilityLabel("Back")
                    .accessibilityIdentifier("project-group-editor-back")
                Text("Edit group").t3Font(size: 13, weight: .semibold)
            }
            .padding(.horizontal, 8)
            .padding(.top, 8)
            TextField(text: $name, prompt: Text(verbatim: group.name)) { Text("Group name") }
                .textFieldStyle(.plain)
                .t3Font(size: 14)
                .focused($nameFocused)
                .onSubmit(finish)
                .padding(.horizontal, 10)
                .frame(height: 30)
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(nameFocused ? palette.ring : palette.input)
                        .allowsHitTesting(false)
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .accessibilityIdentifier("project-group-name")
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(projects) { project in memberRow(project, included: group.contains(project)) }
                }
                .padding(4)
            }
            .frame(height: min(max(0, availableHeight - 132), CGFloat(projects.count * 30 + 8)))
            .padding(.top, 6)
            Rectangle().fill(palette.border.opacity(0.7)).frame(height: 1)
            HStack {
                Button("Delete group") {
                    model.deleteProjectGroup(group.id)
                    back()
                }
                .buttonStyle(.plain)
                .t3Font(size: 13)
                .foregroundStyle(palette.destructive)
                .accessibilityIdentifier("project-group-delete")
                Spacer(minLength: 8)
                Group {
                    if count == 1 { Text("1 project") } else { Text("\(count) projects") }
                }
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
        }
        .onAppear { nameFocused = true }
        .onDisappear { model.renameProjectGroup(group.id, to: name) }
    }

    private func memberRow(_ project: Project, included: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarProjectGroupEditor.memberRow")
        return Button {
            model.setProjectGroupMember(group.id, project: project.id, included: !included)
        } label: {
            HStack(spacing: 8) {
                checkbox(included)
                ProjectIconView(icon: project.icon, fallback: "bubble.left",
                                projectName: project.isScratch ? nil : project.title)
                Text(verbatim: project.displayTitle).t3Font(size: 14).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(hovered == project.id ? palette.itemHighlight : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = project.id } else if hovered == project.id { hovered = nil }
        }
        .accessibilityIdentifier("project-group-member-\(project.id)")
        .accessibilityAddTraits(included ? .isSelected : [])
    }

    private func checkbox(_ on: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("SidebarProjectGroupEditor.checkbox")
        return RoundedRectangle(cornerRadius: 4)
            .fill(on ? palette.primary : .clear)
            .overlay {
                if on {
                    Image(systemName: "checkmark")
                        .t3Font(size: 9, weight: .heavy)
                        .foregroundStyle(palette.primaryForeground)
                } else {
                    RoundedRectangle(cornerRadius: 4).strokeBorder(palette.mutedForeground.opacity(0.6))
                }
            }
            .frame(width: 14, height: 14)
            .accessibilityHidden(true)
    }

    private func finish() {
        model.renameProjectGroup(group.id, to: name)
        back()
    }
}

private struct SidebarProjectSearch: NSViewRepresentable {
    @Binding var text: String

    let handleKey: (NSEvent) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        DiagnosticActivity.shared.count("SidebarProjectSearch.makeNSView")
        let field = NSTextField(string: text)
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = context.environment.t3Typography.interfaceNSFont(size: 14)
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
        DiagnosticActivity.shared.count("SidebarProjectSearch.updateNSView")
        context.coordinator.search = self
        let font = context.environment.t3Typography.interfaceNSFont(size: 14)
        if field.font != font { field.font = font }
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        DiagnosticActivity.shared.count("SidebarProjectSearch.dismantleNSView")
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

import SwiftUI

/// The draft hero's project combobox (T3 Code's DraftHeroHeadline picker): 288pt wide, a search field,
/// 28pt project rows and Add project. Starting without a project is the hero's own link, not a row here.
struct DraftProjectPicker: View {
    enum Destination: Hashable {
        case project(UUID)
        /// No longer offered by the picker: the hero's "or start without a project" link does this.
        case noProject
        case addProject
    }

    @ObservedObject var model: WorkspaceModel
    let finish: (Destination?) -> Void

    @State private var query = ""
    @State private var highlight: Destination?
    @State private var projectOrder: [UUID] = []
    @FocusState private var searchFocused: Bool

    private static let rowHeight: CGFloat = 28

    private var projects: [Project] {
        var sorted = SidebarProjectFilter.orderedProjects(model.projects.sorted { $0.lastActivity > $1.lastActivity })
        if let current = sorted.firstIndex(where: { $0.id == model.project?.id }), current != 0 {
            let preferred = sorted.remove(at: current)
            sorted.insert(preferred, at: 0)
        }
        return sorted
    }

    private var results: (matches: [Project], actions: [Destination], destinations: [Destination]) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rank = Dictionary(uniqueKeysWithValues: projectOrder.enumerated().map { ($1, $0) })
        let matches = projects.filter { term.isEmpty || $0.title.localizedStandardContains(term) }.sorted {
            rank[$0.id, default: projectOrder.count] < rank[$1.id, default: projectOrder.count]
        }
        let actions: [Destination] = term.isEmpty ? [.addProject] : []
        let destinations = matches.map { Destination.project($0.id) } + actions
        return (matches, actions, destinations)
    }

    private var currentDestination: Destination? { highlightedDestination(in: results.destinations) }

    @Environment(\.colorScheme) private var colorScheme

    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.keybindings) private var keybindings
    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("DraftProjectPicker.body")
        let (matches, actions, destinations) = results
        let selected = highlightedDestination(in: destinations)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                LucideIcon(.search, size: 16)
                    .foregroundStyle(palette.mutedForeground.opacity(0.55))
                TextField("Search projects...", text: Binding(get: { query }, set: { value in
                    if query != value { highlight = nil }
                    query = value
                }))
                    .textFieldStyle(.plain)
                    .t3Font(size: 14)
                    .focused($searchFocused)
                    .accessibilityLabel("Search projects")
                    .accessibilityIdentifier("draft-project-search")
                    .onSubmit { if let currentDestination { finish(currentDestination) } }
                    .submitScope()
            }
            .frame(height: 26)
            .padding(.bottom, 6)
            .overlay(alignment: .bottom) {
                Rectangle().fill(searchFocused ? palette.ring : palette.border.opacity(0.7)).frame(height: 1)
            }
            .padding(.horizontal, 12)
            .padding(.top, 10)
            if destinations.isEmpty {
                Text("No matching projects.")
                    .t3Font(size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(maxWidth: .infinity)
                    .padding(8)
                    .accessibilityIdentifier("draft-project-no-results")
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(matches) { project in
                                let destination = Destination.project(project.id)
                                row(project.title, destination: destination, selected: selected,
                                    identifier: "draft-project-\(project.id)", project: project)
                                    .id(destination)
                            }
                            if actions.contains(.addProject) {
                                row(String(localized: "Add project"), destination: .addProject, selected: selected,
                                    identifier: "draft-add-project")
                                    .id(Destination.addProject)
                            }
                        }
                        .padding(4)
                    }
                    .scrollIndicators(.never)
                    .frame(height: min(296, CGFloat(destinations.count) * Self.rowHeight + 8))
                    .onChange(of: selected) { _, value in
                        if let value { reader.scrollTo(value) }
                    }
                }
            }
        }
        .frame(width: 288)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Draft project chooser")
        .accessibilityIdentifier("draft-project-chooser")
        .defaultFocus($searchFocused, true)
        .onAppear { searchFocused = true }
        .onChange(of: projects.map(\.id), initial: true) { _, ids in
            // Keep rows in place until the picker reopens, including while filtering.
            let known = Set(projectOrder)
            let newIDs = ids.filter { !known.contains($0) }
            if !newIDs.isEmpty { projectOrder.append(contentsOf: newIDs) }
        }
        .background {
            WindowKeyMonitor(includesPopoverFieldEditor: true) { event, window in
                guard (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
                let key = CommandPaletteSession.Key(event, keybindings: keybindings)
                if searchFocused, key == .pinProject, case .project(let id)? = currentDestination {
                    if !event.isARepeat { togglePin(id) }
                    return true
                }
                guard let key else { return false }
                if key == .escape {
                    if !event.isARepeat { finish(nil) }
                    return true
                }
                guard searchFocused else { return false }
                switch key {
                case .up, .down:
                    let destinations = results.destinations
                    if let selected = highlightedDestination(in: destinations), let index = destinations.firstIndex(of: selected) {
                        let offset = key == .up ? -1 : 1
                        highlight = destinations[(index + offset + destinations.count) % destinations.count]
                    }
                    return true
                case .select:
                    if !event.isARepeat, let currentDestination { finish(currentDestination) }
                    return true
                default:
                    return false
                }
            }
        }
    }

    private func highlightedDestination(in destinations: [Destination]) -> Destination? {
        highlight.flatMap { destinations.contains($0) ? $0 : nil } ?? destinations.first
    }

    private func togglePin(_ id: UUID) {
        guard let project = model.projects.first(where: { $0.id == id }) else { return }
        model.setProjectPinned(id, pinned: project.pinned != true)
    }

    private func row(_ title: String, destination: Destination, selected: Destination?, identifier: String,
                     project: Project? = nil) -> some View {
        let _ = DiagnosticActivity.shared.count("DraftProjectPicker.row")
        let current = project != nil && model.project?.id == project?.id
        // Highlight (keyboard or pointer) wins over the current project's quieter selected fill.
        let fill: Color = destination == selected ? palette.itemHighlight : current ? palette.itemSelected : .clear
        return HStack(spacing: 0) {
            Button { finish(destination) } label: {
                HStack(spacing: 8) {
                    Group {
                        if let project {
                            ProjectIconView(icon: project.icon, projectName: project.title)
                        } else {
                            LucideIcon(.folderPlus, size: 16).foregroundStyle(palette.mutedForeground)
                        }
                    }
                    .frame(width: 16)
                    .accessibilityHidden(true)
                    Text(verbatim: title)
                        .lineLimit(1)
                        .t3Font(size: 14)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: Self.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text(verbatim: title))
            .accessibilityAddTraits(current ? .isSelected : [])
            .accessibilityIdentifier(identifier)
            if let project {
                let pinned = project.pinned == true
                let action = pinned ? String(localized: "Unpin \(project.title)") : String(localized: "Pin \(project.title)")
                Button { togglePin(project.id) } label: {
                    Image(systemName: pinned ? "pin.fill" : "pin")
                        .t3Font(size: 11)
                        .foregroundStyle(palette.mutedForeground)
                        .opacity(pinned || destination == selected ? 1 : 0)
                        .frame(width: 24, height: Self.rowHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(keybindings.hint(action, for: .threadPin, in: CommandPaletteSession.Key.keybindingContext))
                .accessibilityLabel(action)
                .accessibilityIdentifier("draft-project-pin-\(project.id)")
            }
        }
        .onHover { hovering in
            if hovering { highlight = destination }
        }
        .background(fill, in: RoundedRectangle(cornerRadius: 4))
    }
}

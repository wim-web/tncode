import AppKit
import Carbon

enum CommandPaletteAction: Hashable {
    case chooseProject
    case newThread(UUID)
    case newScratchThread
    case addProject
    case home
    case settings
    case projectSettings(UUID)
    case openSetting(SettingsPage, anchor: SettingsAnchor?, projectID: UUID?, keybinding: KeybindingCommand? = nil)
    case findInCurrentThread(SidebarMessageSearch.Thread)
    case findInBrowser(UUID)
    case searchWorkspace(WorkspaceFileSearch.Mode)
    case openWorkspaceFile(WorkspaceFileSearch.Destination)
    case openProject(UUID)
    case openThread(UUID, project: UUID)
    case openMessage(UUID, project: UUID, occurrence: TranscriptOccurrence, term: TranscriptSearchTerm)

    var identifier: String {
        switch self {
        case .chooseProject: "new-thread-in"
        case .newThread(let id): "new-thread-project-\(id)"
        case .newScratchThread: "no-project"
        case .addProject: "add-project"
        case .home: "home"
        case .settings: "settings"
        case .projectSettings(let id): "project-settings-\(id)"
        case .openSetting(let page, let anchor, _, let keybinding):
            "setting-\(keybinding.map { "keybinding-\($0.rawValue)" } ?? anchor?.rawValue ?? page.rawValue)"
        case .findInCurrentThread: "find-current-thread"
        case .findInBrowser: "find-in-browser-page"
        case .searchWorkspace(.files): "go-to-file"
        case .searchWorkspace(.contents): "search-project-contents"
        case .openWorkspaceFile(let destination):
            destination.line.map { "content-result-\(destination.target.path):\($0)" }
                ?? "file-result-\(destination.target.path)"
        case .openProject(let id): "project-\(id)"
        case .openThread(let id, _): "thread-\(id)"
        case .openMessage(let id, _, let match, _): "message-\(id)-\(match.messageID)"
        }
    }
}

struct CommandPaletteRow: Identifiable {
    let action: CommandPaletteAction
    let title: String
    let icon: String
    var detail: String? = nil
    var searchTerms: String = ""
    var project: Project?
    var projectShortcut: CommandPaletteSession.Key?
    /// The app's own key for this command, shown at the row's trailing edge (T3 Code's CommandShortcut).
    var shortcut: String? = nil
    /// Part of the title drawn semibold, such as the project in "New thread in …".
    var titleEmphasis: String? = nil
    /// Second line shown under the title in place of `detail`; display only, not searched.
    var subtitle: String? = nil
    /// Project a thread or message row belongs to, shown with its icon.
    var contextProject: Project? = nil
    /// When the thread was last used, shown as relative time at the trailing edge.
    var date: Date? = nil
    var id: CommandPaletteAction { action }

    private func rank(for words: [String], exact: Bool) -> Int? {
        // Rows show their title localized; match it as shown and in English.
        let shownTitle = NSLocalizedString(title, comment: "")
        let labels = Set([Self.fold(shownTitle), Self.fold(title)])
        let phrase = words.joined(separator: " ")
        if labels.contains(phrase) { return 0 }
        if labels.contains(where: { $0.hasPrefix(phrase) }) { return 1 }
        if labels.contains(where: { label in exact ? label.contains(phrase) : words.allSatisfy(label.contains) }) { return 2 }
        let searchable = Self.fold([shownTitle, title, detail, searchTerms].compactMap { $0 }.joined(separator: " "))
        return (exact ? searchable.contains(phrase) : words.allSatisfy(searchable.contains)) ? 3 : nil
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    static func matching(_ query: String, in rows: [Self]) -> [Self] {
        let phrase = TranscriptSearchTerm.quotedPhrase(in: query)
        let words = fold(phrase ?? query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return rows }
        return rows.compactMap { row in row.rank(for: words, exact: phrase != nil).map { ($0, row) } }
            .sorted { $0.0 < $1.0 }
            .map(\.1)
    }
}

struct CommandPaletteGroup: Identifiable {
    enum Kind: String {
        case actions = "Actions"
        case projects = "Projects"
        case recentThreads = "Recent Threads"
        case threads = "Threads"
        case settings = "Settings"
        case messages = "In messages"
        case files = "Files"
        case contents = "Matches"
    }

    let id: Kind
    var rows: [CommandPaletteRow]
    /// Heading shown instead of the kind's label, such as the project name over file results.
    var title: String? = nil
}

struct CommandPaletteContents {
    let projects: [Project]
    let availableProjects: [Project]
    let preferredProject: UUID?
    let threads: [SidebarThread]
    let activeThread: UUID?
    let canStartScratchThread: Bool
    var findThread: SidebarMessageSearch.Thread? = nil
    var findBrowserTab: UUID? = nil
    var settingsProject: Project? = nil
    var defaultProject: UUID? = nil
    var activeScratchProject: Project? = nil
    var sidebarProjectGroups: [Project]? = nil
    var settings: [SettingsSearchResult] = []
    /// Where the commands' shortcut hints come from.
    var keybindings = KeybindingConfig.defaults

    private func shortcut(_ command: KeybindingCommand, in context: KeybindingContext = .init()) -> String? {
        keybindings.label(for: command, in: context)
    }

    var localThreadProject: Project? {
        let groups = sidebarProjectGroups ?? availableProjects
        let project = activeScratchProject ?? groups.first { $0.id == preferredProject }
            ?? groups.first { $0.id == defaultProject } ?? groups.first
        return availableThreadProject(project)
    }

    func newThreadProject(inCurrentProject: Bool, sidebarScope: Set<UUID> = [], grouped: Bool = false) -> Project? {
        let groups = sidebarProjectGroups ?? availableProjects
        if !inCurrentProject, !grouped, sidebarScope.count == 1 {
            return availableThreadProject(groups.first { sidebarScope.contains($0.id) })
        }
        guard inCurrentProject || groups.count == 1 || groups.isEmpty else { return nil }
        return localThreadProject
    }

    private func availableThreadProject(_ project: Project?) -> Project? {
        guard let project else { return nil }
        if project.isScratch { return project }
        return availableProjects.first { $0.id == project.id }
    }

    var commands: [CommandPaletteRow] {
        var rows: [CommandPaletteRow] = []
        if let project = localThreadProject {
            rows.append(.init(action: .newThread(project.id), title: String(localized: "New thread in \(project.displayTitle)"),
                              icon: "square.and.pencil", searchTerms: "chat create draft", shortcut: shortcut(.chatNewLocal),
                              titleEmphasis: project.displayTitle))
        }
        if !(sidebarProjectGroups ?? availableProjects).isEmpty {
            rows.append(.init(action: .chooseProject, title: "New thread in...", icon: "square.and.pencil",
                              searchTerms: "new thread project pick choose select"))
        }
        if canStartScratchThread {
            rows.append(.init(action: .newScratchThread, title: "New thread without a project",
                              icon: "bubble.left", searchTerms: "no project scratch chat", shortcut: shortcut(.chatNewWithoutProject)))
        }
        if let findThread {
            rows.append(.init(action: .findInCurrentThread(findThread), title: "Find in current thread",
                              icon: "text.magnifyingglass", searchTerms: "search messages", shortcut: shortcut(.chatFind)))
        }
        if let findBrowserTab {
            rows.append(.init(action: .findInBrowser(findBrowserTab), title: "Find on page in browser",
                              icon: "text.magnifyingglass", searchTerms: "find search browser preview page",
                              shortcut: shortcut(.previewFind, in: .init(previewFocus: true))))
        }
        rows.append(.init(action: .searchWorkspace(.files), title: "Go to file", icon: "doc.text.magnifyingglass",
                          searchTerms: "open file file picker find file quick open", shortcut: shortcut(.filePickerToggle)))
        rows.append(.init(action: .searchWorkspace(.contents), title: "Search project contents",
                          icon: "text.magnifyingglass", searchTerms: "find in files grep content search text search",
                          shortcut: shortcut(.projectSearchToggle)))
        rows.append(.init(action: .addProject, title: "Add project", icon: "folder.badge.plus",
                          searchTerms: "open local folder directory repository new project"))
        if preferredProject != nil {
            rows.append(.init(action: .home, title: "Go to home", icon: "house"))
        }
        rows.append(.init(action: .settings, title: "Open settings", icon: "gearshape",
                          searchTerms: "settings preferences configuration"))
        if let settingsProject {
            rows.append(.init(action: .projectSettings(settingsProject.id), title: "Project settings",
                              icon: "folder", detail: settingsProject.title,
                              searchTerms: "overview name folder path checkout model pin"))
        }
        return rows
    }

    func projectChoices(in order: [CommandPaletteAction] = []) -> [CommandPaletteRow] {
        let preferred = localThreadProject
        let prefersScratch = preferred?.isScratch == true
        let preferredFolder = prefersScratch ? nil : preferred
        let projects = (preferredFolder.map { [$0] } ?? []) + availableProjects.filter { $0.id != preferredFolder?.id }
        var rows = projects.map { project in
            let detail = [project.id == preferredProject ? String(localized: "Current") : nil,
                          String(localized: "Local"), project.path].compactMap { $0 }.joined(separator: " · ")
            return CommandPaletteRow(action: .newThread(project.id), title: project.title, icon: "folder",
                                     detail: detail, project: project)
        }
        if canStartScratchThread {
            let index: Int
            if prefersScratch {
                index = 0
            } else if let groups = sidebarProjectGroups,
                      let scratch = groups.firstIndex(where: { $0.isScratch && $0.pinned == true }) {
                let beforeScratch = Set(groups[..<scratch].map(\.id))
                index = projects.filter { $0.id == preferredFolder?.id || beforeScratch.contains($0.id) }.count
            } else {
                index = min(projects.count, projects.filter { $0.pinned == true }.count + 1)
            }
            rows.insert(.init(action: .newScratchThread, title: "No project", icon: "bubble.left",
                              searchTerms: "without project none scratch", projectShortcut: .newScratchThread), at: index)
        }
        if rows.isEmpty { return [.init(action: .addProject, title: "Add project", icon: "folder.badge.plus")] }
        if !order.isEmpty {
            let ranks = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
            rows.sort { ranks[$0.id, default: order.count] < ranks[$1.id, default: order.count] }
        }
        for (offset, index) in rows.indices.filter({ rows[$0].project != nil }).prefix(9).enumerated() {
            rows[index].projectShortcut = .projectNumber(offset + 1)
        }
        return rows
    }

    private func threadRow(_ thread: SidebarThread) -> CommandPaletteRow {
        CommandPaletteRow(action: .openThread(thread.id, project: thread.project.id),
                          title: thread.thread.title, icon: "bubble.left", detail: thread.project.displayTitle,
                          contextProject: thread.project, date: thread.thread.lastActiveAt)
    }

    func messageSearch(for query: String, choosingProject: Bool) -> SidebarMessageSearch? {
        guard !choosingProject, !query.hasPrefix(">"), let term = TranscriptSearchTerm(paletteQuery: query) else { return nil }
        let candidates = threads.compactMap { thread -> SidebarMessageSearch.Thread? in
            guard CommandPaletteRow.matching(query, in: [threadRow(thread)]).isEmpty else { return nil }
            return .init(projectID: thread.project.id, threadID: thread.id)
        }
        guard !candidates.isEmpty else { return nil }
        return SidebarMessageSearch(term: term, threads: candidates)
    }

    func results(for query: String, choosingProject: Bool) -> [CommandPaletteRow] {
        groups(for: query, choosingProject: choosingProject).flatMap(\.rows)
    }

    func groups(for query: String, choosingProject: Bool, search: SidebarMessageSearch? = nil,
                matches: [UUID: SidebarMessageSearch.Match] = [:], projectOrder: [CommandPaletteAction] = []) -> [CommandPaletteGroup] {
        if choosingProject {
            let rows = CommandPaletteRow.matching(query, in: projectChoices(in: projectOrder))
            return rows.isEmpty ? [] : [.init(id: .projects, rows: rows)]
        }
        if query.hasPrefix(">") {
            let rows = CommandPaletteRow.matching(String(query.dropFirst()), in: commands)
            return rows.isEmpty ? [] : [.init(id: .actions, rows: rows)]
        }

        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let visibleThreads = searching ? threads : Array(threads.lazy.filter { $0.id != activeThread }.prefix(12))
        let projectRows = searching ? projects.map {
            CommandPaletteRow(action: .openProject($0.id), title: $0.title, icon: "folder", detail: $0.path)
        } : []
        let settingsRows = searching ? settings.map { result in
            CommandPaletteRow(action: .openSetting(result.page, anchor: result.anchor,
                                                   projectID: result.page == .project ? settingsProject?.id : nil,
                                                   keybinding: result.keybinding),
                              title: result.title, icon: result.page.icon,
                              detail: result.anchor == nil && result.keybinding == nil ? nil : result.page.title,
                              searchTerms: result.keywords,
                              subtitle: String(localized: "Settings · \(result.page.title)"))
        } : []
        let rows = CommandPaletteRow.matching(query, in: commands + visibleThreads.map(threadRow) + projectRows + settingsRows)
        var groups = rows.reduce(into: [CommandPaletteGroup]()) { groups, row in
            let kind: CommandPaletteGroup.Kind
            switch row.action {
            case .openProject: kind = .projects
            case .openThread: kind = searching ? .threads : .recentThreads
            case .openSetting: kind = .settings
            default: kind = .actions
            }
            if let index = groups.firstIndex(where: { $0.id == kind }) {
                groups[index].rows.append(row)
            } else {
                groups.append(.init(id: kind, rows: [row]))
            }
        }
        if let search, !matches.isEmpty {
            let threadByID = Dictionary(threads.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let messageRows = search.threads.lazy.compactMap { target -> CommandPaletteRow? in
                guard let thread = threadByID[target.threadID], thread.project.id == target.projectID,
                      let match = matches[target.threadID] else { return nil }
                return CommandPaletteRow(
                    action: .openMessage(thread.id, project: thread.project.id, occurrence: match.occurrence, term: search.term),
                    title: thread.thread.title, icon: "text.bubble", detail: match.excerpt, contextProject: thread.project
                )
            }
            let limitedRows = Array(messageRows.prefix(10))
            if !limitedRows.isEmpty { groups.append(.init(id: .messages, rows: limitedRows)) }
        }
        return groups
    }
}

struct CommandPaletteSession {
    enum Key: Equatable {
        case toggle(WorkspaceFileSearch.Mode?)
        case escape, up, down, select, backspace
        case projectNumber(Int), newScratchThread, pinProject

        /// What keybindings' `when` clauses see while the palette has the keys.
        static let keybindingContext = KeybindingContext()

        var keybinding: KeybindingCommand? {
            switch self {
            case .projectNumber(let number): KeybindingCommand.threadJumps[number - 1]
            case .newScratchThread: .chatNewWithoutProject
            case .pinProject: .threadPin
            case .toggle(nil): .commandPaletteToggle
            case .toggle(.files): .filePickerToggle
            case .toggle(.contents): .projectSearchToggle
            default: nil
            }
        }

        func shortcutLabel(in keybindings: KeybindingConfig) -> String? {
            keybinding.flatMap { keybindings.label(for: $0, in: Self.keybindingContext) }
        }

        init?(_ event: NSEvent, keybindings: KeybindingConfig = .defaults) {
            switch keybindings.command(for: event, in: Self.keybindingContext) {
            case .commandPaletteToggle?: self = .toggle(nil)
            case .filePickerToggle?: self = .toggle(.files)
            case .projectSearchToggle?: self = .toggle(.contents)
            case .threadPin?: self = .pinProject
            case .chatNewWithoutProject?: self = .newScratchThread
            case let command? where command.isThreadJump:
                guard let index = command.jumpIndex else { return nil }
                self = .projectNumber(index + 1)
            default:
                let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                guard modifiers.isEmpty else { return nil }
                switch Int(event.keyCode) {
                case kVK_Escape: self = .escape
                case kVK_UpArrow: self = .up
                case kVK_DownArrow: self = .down
                case kVK_Return, kVK_ANSI_KeypadEnter: self = .select
                case kVK_Delete: self = .backspace
                default: return nil
                }
            }
        }
    }

    enum Response: Equatable {
        case toggleProjectPin(UUID)
        case ignored
        case handled
        case close
        case run(CommandPaletteAction)
    }

    struct Search: Equatable {
        let request: SidebarMessageSearch
        let queryRevision: UUID
        let latestMessageID: String?
    }

    struct FileSearch: Equatable {
        let request: WorkspaceFileSearch
        let queryRevision: UUID
    }

    private struct WorkspaceSearchContext {
        let mode: WorkspaceFileSearch.Mode
        let parentQuery: String
        let parentHighlight: CommandPaletteAction?
    }

    private var parentQuery: String?
    private var highlight: CommandPaletteAction?
    private var queryRevision = UUID()
    private var searchResult: (search: Search, matches: [UUID: SidebarMessageSearch.Match])?
    private var failedSearch: Search?
    private var workspaceSearch: WorkspaceSearchContext?
    private var fileResult: (search: FileSearch, result: Result<WorkspaceFileSearch.Results, Error>)?

    init(choosingProject: Bool = false, fileSearchMode: WorkspaceFileSearch.Mode? = nil) {
        parentQuery = choosingProject ? "" : nil
        if let fileSearchMode {
            setWorkspaceSearch(fileSearchMode)
        }
    }

    var choosingProject: Bool { parentQuery != nil }
    var fileSearchMode: WorkspaceFileSearch.Mode? { workspaceSearch?.mode }
    var query = "" { didSet { resetResults() } }
    var fileOptions = WorkspaceFileSearch.Options() { didSet { resetResults() } }

    mutating func resetResults() {
        highlight = nil
        queryRevision = UUID()
        searchResult = nil
        failedSearch = nil
        fileResult = nil
    }

    func messageSearch(in contents: CommandPaletteContents, latestMessageID: String?) -> Search? {
        guard workspaceSearch == nil else { return nil }
        return contents.messageSearch(for: query, choosingProject: choosingProject).map {
            Search(request: $0, queryRevision: queryRevision, latestMessageID: latestMessageID)
        }
    }

    func messageMatches(for search: Search?) -> [UUID: SidebarMessageSearch.Match]? {
        searchResult?.search == search ? searchResult?.matches : nil
    }

    mutating func receive(_ matches: [UUID: SidebarMessageSearch.Match], for search: Search) {
        guard search.queryRevision == queryRevision else { return }
        searchResult = (search, matches)
        failedSearch = nil
    }

    /// The message search could not read the threads; it settles with no results and says so.
    mutating func fail(_ search: Search) {
        guard search.queryRevision == queryRevision else { return }
        searchResult = (search, [:])
        failedSearch = search
    }

    func messageSearchFailed(for search: Search?) -> Bool {
        search != nil && failedSearch == search
    }

    func fileSearch(at location: WorkspaceFilesLocation?) -> FileSearch? {
        guard let mode = fileSearchMode, let location else { return nil }
        if mode == .contents {
            guard query.utf16.count <= WorkspaceFileSearch.queryLimit,
                  !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        }
        let request = WorkspaceFileSearch(location: location, mode: mode, query: query, options: fileOptions)
        return FileSearch(request: request, queryRevision: queryRevision)
    }

    func fileResult(for search: FileSearch?) -> Result<WorkspaceFileSearch.Results, Error>? {
        fileResult?.search == search ? fileResult?.result : nil
    }

    mutating func receive(_ result: Result<WorkspaceFileSearch.Results, Error>, for search: FileSearch) {
        guard search.queryRevision == queryRevision else { return }
        fileResult = (search, result)
    }

    func selected(in rows: [CommandPaletteRow]) -> CommandPaletteRow? {
        highlighted(in: rows) ?? rows.first
    }

    func highlighted(in rows: [CommandPaletteRow]) -> CommandPaletteRow? {
        rows.first { $0.action == highlight }
    }

    mutating func hover(_ action: CommandPaletteAction) {
        highlight = action
    }

    mutating func back() {
        if let workspaceSearch {
            self.workspaceSearch = nil
            query = workspaceSearch.parentQuery
            highlight = workspaceSearch.parentHighlight
            return
        }
        guard let parentQuery else { return }
        self.parentQuery = nil
        query = parentQuery
    }

    mutating func select(_ action: CommandPaletteAction) -> Response {
        if action == .chooseProject {
            parentQuery = query
            query = ""
            return .handled
        }
        if case .searchWorkspace(let mode) = action {
            setWorkspaceSearch(mode, parentQuery: query, parentHighlight: action)
            return .handled
        }
        return .run(action)
    }

    private mutating func setWorkspaceSearch(_ mode: WorkspaceFileSearch.Mode?, parentQuery: String = "",
                                             parentHighlight: CommandPaletteAction? = nil) {
        workspaceSearch = mode.map { WorkspaceSearchContext(mode: $0, parentQuery: parentQuery,
                                                            parentHighlight: parentHighlight) }
        fileOptions = .init()
        query = ""
    }

    mutating func handle(_ key: Key, rows: [CommandPaletteRow], repeated: Bool, composing: Bool) -> Response {
        guard !composing else { return .ignored }
        switch key {
        case .toggle(let mode):
            guard !repeated else { return .handled }
            guard mode != fileSearchMode else { return .close }
            parentQuery = nil
            setWorkspaceSearch(mode)
            return .handled
        case .escape where workspaceSearch != nil:
            if !repeated { back() }
            return .handled
        case .escape:
            return repeated ? .handled : .close
        case .up, .down:
            if choosingProject, key == .down, highlight == nil {
                highlight = rows.first?.id
                return .handled
            }
            if let selected = selected(in: rows), let index = rows.firstIndex(where: { $0.id == selected.id }) {
                let step = key == .up ? -1 : 1
                highlight = rows[(index + step + rows.count) % rows.count].id
            }
            return .handled
        case .projectNumber, .newScratchThread:
            guard choosingProject else { return .ignored }
            guard !repeated, let row = rows.first(where: { $0.projectShortcut == key }) else { return .handled }
            return .run(row.action)
        case .pinProject:
            guard choosingProject, let project = selected(in: rows)?.project else { return .ignored }
            return repeated ? .handled : .toggleProjectPin(project.id)
        case .select:
            guard !repeated, let action = selected(in: rows)?.action else { return .handled }
            return select(action)
        case .backspace:
            guard query.isEmpty, choosingProject, !repeated else { return .ignored }
            back()
            return .handled
        }
    }
}

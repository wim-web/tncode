import SwiftUI

struct CommandPaletteView: View {
    private enum SearchField: Hashable {
        case command
        case workspace(WorkspaceFileSearch.Mode)
    }

    let contents: CommandPaletteContents
    let latestMessageID: String?
    let searchMessages: (SidebarMessageSearch) async throws -> [UUID: SidebarMessageSearch.Match]
    let filesLocation: WorkspaceFilesLocation?
    let activeFilesLocation: () -> WorkspaceFilesLocation?
    let toggleProjectPin: (UUID) -> Void
    let finish: (CommandPaletteAction?) -> Void

    @State private var session: CommandPaletteSession
    @State private var projectOrder: [CommandPaletteAction] = []
    /// Relative times count from when the palette opened, so rows do not change while it is open.
    @State private var openedAt = Date()
    @FocusState private var focusedField: SearchField?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.t3Typography) private var typography
    @Environment(\.keybindings) private var keybindings

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    init(contents: CommandPaletteContents, latestMessageID: String?, startingAt session: CommandPaletteSession = .init(),
         filesLocation: WorkspaceFilesLocation? = nil, activeFilesLocation: @escaping () -> WorkspaceFilesLocation? = { nil },
         searchMessages: @escaping (SidebarMessageSearch) async throws -> [UUID: SidebarMessageSearch.Match],
         toggleProjectPin: @escaping (UUID) -> Void = { _ in },
         finish: @escaping (CommandPaletteAction?) -> Void) {
        self.contents = contents
        self.latestMessageID = latestMessageID
        self.filesLocation = filesLocation
        self.activeFilesLocation = activeFilesLocation
        self.searchMessages = searchMessages
        self.toggleProjectPin = toggleProjectPin
        self.finish = finish
        _session = State(initialValue: session)
    }

    private var search: CommandPaletteSession.Search? {
        session.messageSearch(in: contents, latestMessageID: latestMessageID)
    }

    private func groups(for search: CommandPaletteSession.Search?) -> [CommandPaletteGroup] {
        if let mode = session.fileSearchMode {
            guard filesLocation == activeFilesLocation(), case let .success(result) = fileResult,
                  !result.matches.isEmpty else { return [] }
            return [CommandPaletteGroup(id: mode == .files ? .files : .contents, rows: result.matches.map { match in
                let destination = match.destination
                let path = destination.target.path
                if let line = destination.line {
                    return CommandPaletteRow(action: .openWorkspaceFile(destination), title: "\(path):\(line)",
                                             icon: "doc.text", detail: match.snippet)
                }
                return CommandPaletteRow(action: .openWorkspaceFile(destination),
                                         title: String(path.split(separator: "/").last ?? ""),
                                         icon: "doc", detail: path)
            }, title: mode == .files ? projectName : nil)]
        }
        return contents.groups(for: session.query, choosingProject: session.choosingProject, search: search?.request,
                               matches: session.messageMatches(for: search) ?? [:], projectOrder: projectOrder)
    }

    private var fileSearch: CommandPaletteSession.FileSearch? { session.fileSearch(at: filesLocation) }

    private var fileResult: Result<WorkspaceFileSearch.Results, Error>? { session.fileResult(for: fileSearch) }

    private var searchField: SearchField { session.fileSearchMode.map(SearchField.workspace) ?? .command }

    /// The project whose checkout the file modes search, named in their heading and placeholder.
    private var projectName: String? { contents.settingsProject?.displayTitle }

    private var prompt: String {
        switch session.fileSearchMode {
        case .files: String(localized: "Search files…")
        case .contents: projectName.map { String(localized: "Search in \($0)") } ?? String(localized: "Search file contents…")
        case nil: session.choosingProject ? String(localized: "Search...")
                                          : String(localized: "Search commands, projects, and threads...")
        }
    }

    private enum FileStatus {
        case info(String)
        case searching
        case error(String)
    }

    /// The file picker's empty state (files/ProjectFilePicker.tsx).
    private var fileEmptyMessage: String {
        guard filesLocation != nil else {
            return String(localized: "Open a thread with an available checkout to search its files.")
        }
        let searching = !session.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch fileResult {
        case nil:
            return searching ? String(localized: "Searching workspace files…") : String(localized: "Indexing workspace files…")
        case .failure(let error): return error.localizedDescription
        case .success:
            return searching ? String(localized: "No matching files.") : String(localized: "No files found.")
        }
    }

    /// The bar over content search results (search/ProjectContentSearchDialog.tsx).
    private var contentStatus: FileStatus? {
        guard filesLocation != nil, !session.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        if session.query.utf16.count > WorkspaceFileSearch.queryLimit {
            return .error(String(localized: "Search is limited to \(WorkspaceFileSearch.queryLimit) characters."))
        }
        switch fileResult {
        case nil: return .searching
        case .failure(let error): return .error(error.localizedDescription)
        case .success(let result):
            if result.invalidRegex { return .error(String(localized: "Invalid regular expression. Showing literal matches.")) }
            let results = result.matches.count
            let files = Set(result.matches.map(\.destination.target.path)).count
            return .info(result.limited ? String(localized: "\(results)+ results in \(files) files")
                                        : String(localized: "\(results) results in \(files) files"))
        }
    }

    private var contentEmptyMessage: String {
        guard filesLocation != nil else {
            return String(localized: "Open a thread with an available checkout to search its files.")
        }
        if case .success = fileResult, !session.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(localized: "No results found.")
        }
        return String(localized: "Type to search across your project.")
    }

    /// tncode caps the file list; say so under the results.
    private var fileListNotice: String? {
        guard session.fileSearchMode == .files, case .success(let result) = fileResult, result.limited else { return nil }
        return String(localized: "Search limit reached. Refine your query for more matches.")
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.body")
        let search = self.search
        let groups = groups(for: search)
        let rows = groups.flatMap(\.rows)
        let selected = (session.choosingProject ? session.highlighted(in: rows) : session.selected(in: rows))?.id
        let searching = search != nil && session.messageMatches(for: search) == nil
        let searchFailed = session.messageSearchFailed(for: search)
        let mode = session.fileSearchMode
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                if session.choosingProject || mode != nil {
                    Button(action: back) {
                        Label("Back", systemImage: "arrow.left").labelStyle(.iconOnly).t3Font(size: 13)
                    }
                    .buttonStyle(T3IconButtonStyle(size: 24))
                    .accessibilityIdentifier("command-palette-back")
                } else {
                    Image(systemName: "magnifyingglass")
                        .t3Font(size: 14)
                        .foregroundStyle(palette.mutedForeground)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                }
                TextField(prompt, text: $session.query)
                    .textFieldStyle(.plain)
                    .t3Font(size: 14)
                    .focused($focusedField, equals: searchField)
                    .accessibilityIdentifier("command-palette-search")
                    .disabled(mode != nil && filesLocation == nil)
                    .id(searchField)
                if mode == .contents {
                    searchOptions
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, mode == .contents ? 10 : 12)
            .frame(height: 48)
            if mode == .contents, let status = contentStatus {
                contentStatusBar(status)
            }
            if rows.isEmpty {
                emptyState(mode: mode, searching: searching, searchFailed: searchFailed)
            } else {
                resultList(groups, selected: selected, showsFileStatus: fileListNotice != nil)
            }
            if let notice = fileListNotice, !rows.isEmpty {
                Text(notice)
                    .t3Font(size: 12)
                    .foregroundStyle(palette.mutedForeground)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .accessibilityIdentifier("command-palette-file-status")
            }
            footer(mode: mode, searching: searching, rowsShown: !rows.isEmpty)
        }
        .onChange(of: contents.projectChoices().map(\.id), initial: true) { _, ids in
            let known = Set(projectOrder)
            projectOrder.append(contentsOf: ids.filter { !known.contains($0) })
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(mode == .files ? "File picker" : mode == .contents ? "Search project contents" : "Command palette")
        .accessibilityIdentifier(mode == .files ? "project-file-picker" : mode == .contents ? "project-content-search" : "command-palette")
        .defaultFocus($focusedField, searchField)
        .task(id: searchField) {
            await Task.yield()
            guard !Task.isCancelled else { return }
            focusedField = searchField
        }
        .onChange(of: filesLocation) { _, _ in
            if mode != nil {
                session.resetResults()
                focusedField = searchField
            }
        }
        .task(id: search) {
            guard let search else { return }
            do {
                try await Task.sleep(for: .milliseconds(150))
                let matches = try await searchMessages(search.request)
                try Task.checkCancellation()
                session.receive(matches, for: search)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                session.fail(search)
            }
        }
        .task(id: fileSearch) {
            guard let fileSearch else { return }
            do {
                if !fileSearch.request.query.isEmpty { try await Task.sleep(for: .milliseconds(120)) }
                let result = try await fileSearch.request.run()
                try Task.checkCancellation()
                guard activeFilesLocation() == fileSearch.request.location else { return }
                session.receive(.success(result), for: fileSearch)
            } catch {
                guard !Task.isCancelled, activeFilesLocation() == fileSearch.request.location else { return }
                session.receive(.failure(error), for: fileSearch)
            }
        }
        .background {
            WindowKeyMonitor { event, window in
                guard let key = CommandPaletteSession.Key(event, keybindings: keybindings) else { return false }
                switch key {
                case .escape, .toggle: break
                default:
                    guard focusedField == searchField,
                          (window.firstResponder as? NSTextView)?.isFieldEditor == true else { return false }
                }
                let currentRows = self.groups(for: self.search).flatMap(\.rows)
                return handle(session.handle(key, rows: currentRows, repeated: event.isARepeat,
                                             composing: (window.firstResponder as? NSTextInputClient)?.hasMarkedText() == true))
            }
        }
    }

    /// CommandPaletteResults' empty state, or the file picker's and content search's.
    private func emptyState(mode: WorkspaceFileSearch.Mode?, searching: Bool, searchFailed: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.emptyState")
        let (message, identifier): (String, String) = switch mode {
        case .files: (fileEmptyMessage, "command-palette-file-status")
        case .contents:
            (contentEmptyMessage, filesLocation == nil ? "command-palette-file-status" : "command-palette-empty")
        case nil:
            if session.choosingProject {
                (String(localized: "No matching commands, projects, or threads."), "command-palette-empty")
            } else if session.query.hasPrefix(">") {
                (String(localized: "No matching actions."), "command-palette-empty")
            } else if searching {
                (String(localized: "Searching thread messages…"), "command-palette-searching")
            } else if searchFailed {
                (String(localized: "Couldn't search thread messages."), "command-palette-search-failed")
            } else {
                (String(localized: "No matching commands, projects, or threads."), "command-palette-empty")
            }
        }
        return Text(message)
            .t3Font(size: 14)
            .foregroundStyle(palette.mutedForeground)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.vertical, 40)
            .accessibilityIdentifier(identifier)
    }

    /// The 36pt bar over content search results: progress, the count, or what went wrong.
    private func contentStatusBar(_ status: FileStatus) -> some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.contentStatusBar")
        return HStack(spacing: 8) {
            switch status {
            case .searching:
                ProgressView().controlSize(.mini)
                Text("Searching…")
            case .info(let text):
                Text(verbatim: text)
            case .error(let text):
                Text(verbatim: text).foregroundStyle(palette.destructiveForeground)
            }
        }
        .t3Font(size: 12)
        .foregroundStyle(palette.mutedForeground)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.border).frame(height: 1) }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("command-palette-file-status")
    }

    /// CommandFooter: key hints in 14pt medium, with message search progress at the trailing edge.
    private func footer(mode: WorkspaceFileSearch.Mode?, searching: Bool, rowsShown: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.footer")
        return HStack(spacing: 12) {
            HStack(spacing: 4) {
                paletteKey(Image(systemName: "arrow.up"))
                paletteKey(Image(systemName: "arrow.down"))
                Text("Navigate")
            }
            paletteHint("Enter", mode == nil ? "Select" : "Open file")
            if session.choosingProject { paletteHint("Backspace", "Back") }
            paletteHint("Esc", mode != nil ? "Back" : "Close")
            Spacer(minLength: 0)
            if searching {
                Text("Searching messages…")
                    .t3Font(size: 12)
                    .accessibilityIdentifier(rowsShown ? "command-palette-searching" : "command-palette-searching-footer")
            }
        }
        .t3Font(size: 14, weight: .medium)
        .foregroundStyle(palette.mutedForeground)
        .lineLimit(1)
        .padding(.horizontal, 16)
        .frame(height: 41)
        .background(palette.commandFooterFill)
        .overlay(alignment: .top) { Rectangle().fill(palette.commandFooterBorder).frame(height: 1) }
    }

    private func resultList(_ groups: [CommandPaletteGroup], selected: CommandPaletteAction?, showsFileStatus: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.resultList")
        let rows = groups.flatMap(\.rows)
        let rowHeight = rows.reduce(0) { $0 + ($1.project == nil && !isTwoLine($1) ? 32 : 48) }
        let height = min(showsFileStatus ? 303 : 331, rowHeight + groups.count * 34 + 16)
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 0) {
                            Group {
                                if let title = group.title {
                                    Text(verbatim: title)
                                } else {
                                    Text(localized: group.id.rawValue)
                                }
                            }
                            .t3Font(size: 12, weight: .medium)
                            .foregroundStyle(palette.mutedForeground)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier(group.id == .messages ? "command-palette-in-messages" : "command-palette-group-\(group.id)")
                            ForEach(group.rows) { row in
                                if session.choosingProject {
                                    projectChoiceRow(row, selected: row.id == selected).id(row.id)
                                } else {
                                    resultRow(row, selected: row.id == selected).id(row.id)
                                }
                            }
                        }
                    }
                }
                .padding(8)
            }
            .scrollIndicators(.never)
            .frame(height: CGFloat(height))
            .onChange(of: selected) { _, id in
                if let id { reader.scrollTo(id) }
            }
        }
    }

    private func isTwoLine(_ row: CommandPaletteRow) -> Bool {
        row.subtitle != nil || row.detail != nil || row.contextProject != nil
    }

    private func projectChoiceRow(_ row: CommandPaletteRow, selected: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.projectChoiceRow")
        let shortcut = row.projectShortcut?.shortcutLabel(in: keybindings)
        return ZStack(alignment: .trailing) {
            Button {
                _ = handle(session.select(row.action))
            } label: {
                HStack(spacing: 8) {
                    if let project = row.project {
                        ProjectIconView(icon: project.icon, size: 16, projectName: project.title)
                    } else {
                        Image(systemName: row.icon).frame(width: 16).foregroundStyle(palette.mutedForeground)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        if let project = row.project {
                            Text(verbatim: project.title)
                        } else {
                            Text(localized: row.title)
                        }
                        if let detail = row.detail {
                            Text(verbatim: detail).t3Font(size: 12)
                                .foregroundStyle(palette.mutedForeground.opacity(0.7))
                        }
                    }
                    .lineLimit(1)
                    Spacer(minLength: row.project == nil ? 0 : 24)
                    if let shortcut {
                        Text(verbatim: shortcut).t3Font(size: 12, weight: .medium)
                            .foregroundStyle(palette.mutedForeground)
                    }
                }
                .t3Font(size: 14)
                .foregroundStyle(palette.foreground)
                .padding(.horizontal, 8)
                .frame(height: row.project == nil ? 32 : 48)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("command-palette-\(row.action.identifier)")
            if let project = row.project, selected || project.pinned == true {
                let pinned = project.pinned == true
                let label = pinned ? String(localized: "Unpin \(project.title)") : String(localized: "Pin \(project.title)")
                Button { toggleProjectPin(project.id) } label: {
                    Image(systemName: pinned ? "pin.fill" : "pin").t3Font(size: 12)
                }
                .buttonStyle(T3IconButtonStyle(size: 24))
                .padding(.trailing, shortcut == nil ? 4 : 34)
                .help(keybindings.hint(label, for: .threadPin, in: CommandPaletteSession.Key.keybindingContext))
                .accessibilityLabel(label)
                .accessibilityIdentifier("command-palette-project-pin-\(project.id)")
            }
        }
        .background(selected ? palette.itemHighlight : .clear, in: RoundedRectangle(cornerRadius: 4))
        .onHover { if $0 { session.hover(row.action) } }
    }

    private func resultRow(_ row: CommandPaletteRow, selected: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.resultRow")
        let identifier = switch row.action {
        case .newThread(let id): "new-thread-in-context-\(id)"
        case .newScratchThread: "new-thread-without-project"
        default: row.action.identifier
        }
        let twoLine = isTwoLine(row)
        return Button {
            guard groups(for: search).contains(where: { $0.rows.contains { $0.id == row.id } }) else { return }
            _ = handle(session.select(row.action))
        } label: {
            HStack(alignment: twoLine ? .top : .center, spacing: 8) {
                Image(systemName: row.icon)
                    .t3Font(size: 13)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(width: 16, height: 20)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 6) {
                        rowTitle(row)
                        // A message row's second line is its snippet, so the project sits beside the title.
                        if row.action.isMessage, let project = row.contextProject {
                            Text(verbatim: project.displayTitle)
                                .t3Font(size: 12)
                                .foregroundStyle(palette.mutedForeground.opacity(0.7))
                                .lineLimit(1)
                                .layoutPriority(-1)
                        }
                    }
                    .frame(minHeight: 20)
                    if twoLine { rowSubtitle(row) }
                }
                Spacer(minLength: 0)
                if let date = row.date {
                    Text(ProviderCheckedTime.text(since: date, now: openedAt))
                        .t3Font(size: 12)
                        .monospacedDigit()
                        .foregroundStyle(palette.mutedForeground.opacity(0.7))
                        .lineLimit(1)
                        .frame(minWidth: 48, minHeight: 20, alignment: .trailing)
                }
                if let shortcut = row.shortcut {
                    Text(verbatim: shortcut)
                        .t3Font(size: 12, weight: .medium)
                        .tracking(1.2)
                        .foregroundStyle(palette.secondaryLabel)
                        .lineLimit(1)
                        .frame(minHeight: 20)
                        .accessibilityHidden(true)
                }
                if row.action == .chooseProject {
                    Image(systemName: "chevron.right").t3Font(size: 12)
                        .foregroundStyle(palette.mutedForeground.opacity(0.7))
                        .frame(minHeight: 20)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
            .background(selected ? palette.itemHighlight : .clear, in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(localized: row.title))
        .accessibilityHint(row.subtitle ?? row.detail ?? "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("command-palette-\(identifier)")
    }

    /// The row title, with "New thread in" naming its project in semibold.
    private func rowTitle(_ row: CommandPaletteRow) -> some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.rowTitle")
        var title = AttributedString(NSLocalizedString(row.title, comment: ""))
        title.font = typography.font(size: 14)
        if let emphasis = row.titleEmphasis, let range = title.range(of: emphasis, options: .backwards) {
            title[range].font = typography.font(size: 14, weight: .semibold)
        }
        return Text(title)
            .lineLimit(1)
            .foregroundStyle(palette.foreground)
    }

    /// The 12pt second line: a thread's project with its icon, a match snippet, a path or a setting's section.
    @ViewBuilder
    private func rowSubtitle(_ row: CommandPaletteRow) -> some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.rowSubtitle")
        let color = palette.mutedForeground.opacity(0.7)
        if !row.action.isMessage, let project = row.contextProject {
            HStack(spacing: 4) {
                ProjectIconView(icon: project.icon, size: 12, projectName: project.title)
                Text(verbatim: project.displayTitle).lineLimit(1)
            }
            .t3Font(size: 12)
            .foregroundStyle(color)
        } else if let text = row.subtitle ?? row.detail {
            Text(verbatim: text)
                .t3Font(size: 12)
                .foregroundStyle(color)
                .lineLimit(1)
                .truncationMode(row.action.isPath ? .head : .tail)
        }
    }

    private func paletteKey<Content: View>(_ content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.paletteKey")
        return content
            .t3Font(size: 12, weight: .medium)
            .imageScale(.small)
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 4)
            .frame(minWidth: 20, minHeight: 20)
            .background(palette.foreground.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
    }

    private func paletteHint(_ key: String, _ label: String) -> some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.paletteHint")
        return HStack(spacing: 4) {
            paletteKey(Text(verbatim: key))
            Text(localized: label)
        }
    }

    /// Aa, ab and .* in one bordered group, as T3 Code's segmented search options.
    private var searchOptions: some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.searchOptions")
        return HStack(spacing: 2) {
            searchOption(Text(verbatim: "Aa"), label: "Match case", id: "match-case", value: $session.fileOptions.caseSensitive)
            searchOption(Text(verbatim: "ab").underline(), label: "Match whole word", id: "whole-word",
                         value: $session.fileOptions.wholeWord)
            searchOption(Text(verbatim: ".*"), label: "Use regular expression", id: "regex", value: $session.fileOptions.regex)
        }
        .padding(2)
        .background(palette.muted.opacity(0.3), in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border) }
    }

    private func searchOption(_ title: Text, label: String, id: String, value: Binding<Bool>) -> some View {
        let _ = DiagnosticActivity.shared.count("CommandPaletteView.searchOption")
        return Button {
            value.wrappedValue.toggle()
            focusedField = searchField
        } label: {
            title.t3Font(size: 12, weight: .medium, design: .monospaced)
        }
        .buttonStyle(SearchOptionStyle(on: value.wrappedValue, palette: palette))
        .help(Text(localized: label))
        .accessibilityLabel(Text(localized: label))
        .accessibilityAddTraits(value.wrappedValue ? .isSelected : [])
        .accessibilityIdentifier("command-palette-" + id)
        .disabled(filesLocation == nil)
    }

    private func back() {
        session.back()
        focusedField = searchField
    }

    private func handle(_ response: CommandPaletteSession.Response) -> Bool {
        switch response {
        case .ignored: return false
        case .handled: focusedField = searchField
        case .toggleProjectPin(let id):
            toggleProjectPin(id)
            focusedField = searchField
        case .close: finish(nil)
        case .run(let action):
            if case .openWorkspaceFile(let destination) = action,
               activeFilesLocation() != destination.target.location { return true }
            finish(action)
        }
        return true
    }
}

private extension CommandPaletteAction {
    var isMessage: Bool {
        if case .openMessage = self { return true }
        return false
    }

    /// Rows whose second line is a path, which keeps its end when it is cut.
    var isPath: Bool {
        switch self {
        case .openProject: true
        case .openWorkspaceFile(let destination): destination.line == nil
        default: false
        }
    }
}

/// Toggle in a segmented group (ui/toggle.tsx `variant="segmented"`): 24pt, radius 6, background when pressed.
private struct SearchOptionStyle: ButtonStyle {
    let on: Bool
    let palette: T3Palette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("SearchOptionStyle.makeBody")
        Chrome(configuration: configuration, on: on, palette: palette, isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let on: Bool
        let palette: T3Palette
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            configuration.label
                .foregroundStyle(on || hovering ? palette.foreground : palette.mutedForeground)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(fill, in: RoundedRectangle(cornerRadius: 6))
                .shadow(color: .black.opacity(on && !palette.isDark ? 0.1 : 0), radius: 1, y: 1)
                .contentShape(RoundedRectangle(cornerRadius: 6))
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .opacity(isEnabled ? 1 : 0.64)
                .onHover { hovering = $0 && isEnabled }
        }

        private var fill: Color {
            if on { return palette.isDark ? palette.input.opacity(0.72) : palette.canvas }
            if hovering { return palette.isDark ? palette.input.opacity(0.32) : palette.canvas.opacity(0.55) }
            return .clear
        }
    }
}

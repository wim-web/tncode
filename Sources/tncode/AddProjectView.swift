import AppKit
import Carbon
import SwiftUI

/// Add project in T3 Code's command dialog, with ghq: ghq's repositories under a fuzzy filter, a pasted Git URL
/// cloned with `ghq get`, a typed folder path, and Browse for a folder outside ghq.
struct AddProjectView: View {
    let request: ProjectPickerRequest
    /// Where a failed add or clone shows, as T3 Code's toasts.
    let toasts: ToastCenter
    /// ghq's repositories, or nil when ghq is not installed.
    let loadCatalog: () async throws -> GhqCatalog?
    /// Whether a folder, with symbolic links resolved, already belongs to a project.
    let isRegistered: (String) -> Bool
    let open: (ProjectSource) async throws -> Void
    let close: () -> Void

    private enum Catalog: Equatable {
        case loading, missing
        case loaded(GhqCatalog)
        case failed(String)
    }

    private enum Row: Identifiable {
        case repository(AddProjectMatch)
        case clone(GhqRemote)
        case folder(URL)
        case browse

        var id: String {
            switch self {
            case .repository(let match): "repository-\(match.repository.relativePath)"
            case .clone: "clone"
            case .folder: "folder"
            case .browse: "browse"
            }
        }
    }

    private struct RowGroup: Identifiable {
        let id: String
        let title: String
        var rows: [Row] = []
        var message: String?
    }

    @State private var query = ""
    @State private var catalog = Catalog.loading
    @State private var highlighted: String?
    @State private var submission: Task<Void, Never>?
    @State private var cloning: GhqRemote?
    @State private var stopping = false
    @State private var browsing = false
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.t3Typography) private var typography

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }
    private var relinking: Bool { request.relinking != nil }
    private var loadedCatalog: GhqCatalog? { if case .loaded(let catalog) = catalog { catalog } else { nil } }

    private var sections: [RowGroup] {
        if let cloning { return [RowGroup(id: "remote", title: "Git URL", rows: [.clone(cloning)])] }
        switch AddProjectQuery(query, allowsRemote: !relinking) {
        case .folder(let url):
            return [RowGroup(id: "folder", title: String(localized: "Folder"), rows: [.folder(url)])]
        case .remote(let remote):
            let row = loadedCatalog?.repository(for: remote).map {
                Row.repository(AddProjectMatch(repository: $0, nameHighlights: [], locationHighlights: []))
            } ?? .clone(remote)
            return [RowGroup(id: "remote", title: "Git URL", rows: [row])]
        case .invalidRemote(let message):
            return [RowGroup(id: "remote", title: "Git URL", message: message)]
        case .search(let text):
            return [repositories(matching: text), RowGroup(id: "other", title: String(localized: "Other"), rows: [.browse])]
        }
    }

    private func repositories(matching text: String) -> RowGroup {
        let title = String(localized: "ghq repositories")
        switch catalog {
        case .loading:
            return RowGroup(id: "ghq", title: title, message: String(localized: "Loading ghq repositories…"))
        case .missing:
            return RowGroup(id: "ghq", title: title, message: GhqClient.Failure.notInstalled.localizedDescription)
        case .failed(let message):
            return RowGroup(id: "ghq", title: title, message: message)
        case .loaded(let catalog):
            let matches = AddProjectSearch.matches(text, in: catalog.repositories)
            let message = !matches.isEmpty ? nil
                : text.isEmpty ? String(localized: "ghq has no repositories yet.") : String(localized: "No matching repositories.")
            return RowGroup(id: "ghq", title: String(localized: "ghq repositories · \(matches.count)"),
                           rows: matches.map(Row.repository), message: message)
        }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("AddProjectView.body")
        let sections = sections
        let rows = sections.flatMap(\.rows)
        let selected = (rows.first { $0.id == highlighted } ?? rows.first)?.id
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .t3Font(size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                TextField(relinking ? String(localized: "Search repositories")
                                    : String(localized: "Search repositories or paste a Git URL"), text: $query)
                    .textFieldStyle(.plain)
                    .t3Font(size: 14)
                    .focused($searchFocused)
                    .disabled(cloning != nil)
                    .accessibilityIdentifier("add-project-search")
            }
            .padding(.horizontal, 12)
            .frame(height: 48)
            // Browse stays under the list, however long ghq's list is.
            list(sections.filter { $0.id != "other" }, selected: selected)
            ForEach(sections.filter { $0.id == "other" }) { group in
                groupView(group, selected: selected)
            }
            .padding([.horizontal, .bottom], 8)
            footer(selected: rows.first { $0.id == selected }, navigable: rows.count > 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Add project"))
        .accessibilityIdentifier("add-project")
        .task {
            await Task.yield()
            searchFocused = true
        }
        .task {
            do {
                let loaded = try await loadCatalog()
                catalog = loaded.map(Catalog.loaded) ?? .missing
            } catch {
                if !Task.isCancelled { catalog = .failed(error.localizedDescription) }
            }
        }
        .onChange(of: query) { _, _ in highlighted = nil }
        .onChange(of: browsing) { _, browsing in
            if !browsing { searchFocused = true }
        }
        .onDisappear {
            if cloning != nil { submission?.cancel() }
        }
        .fileImporter(isPresented: $browsing, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): submit(.localFolder(url))
            case .failure(let failure):
                if (failure as? CocoaError)?.code != .userCancelled {
                    toasts.error(String(localized: "Failed to add project"), failure)
                }
            }
        }
        .fileDialogDefaultDirectory(request.browseDirectory)
        .background {
            WindowKeyMonitor { event, window in
                guard !browsing, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                      (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return false }
                switch Int(event.keyCode) {
                case kVK_Escape:
                    if !event.isARepeat { escape() }
                case kVK_UpArrow: move(-1)
                case kVK_DownArrow: move(1)
                case kVK_Return, kVK_ANSI_KeypadEnter:
                    let rows = self.sections.flatMap(\.rows)
                    if !event.isARepeat, let row = rows.first(where: { $0.id == highlighted }) ?? rows.first { choose(row) }
                default: return false
                }
                return true
            }
        }
    }

    private func list(_ sections: [RowGroup], selected: String?) -> some View {
        let _ = DiagnosticActivity.shared.count("AddProjectView.list")
        let content = sections.reduce(0) { total, group in
            let message = group.message.map { $0.count > 60 ? 52 : 36 } ?? 0
            return total + 28 + group.rows.count * 48 + message
        }
        let height = min(331, content + max(0, sections.count - 1) * 6 + 16)
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(sections) { group in
                        groupView(group, selected: selected)
                    }
                }
                .padding(8)
            }
            .scrollIndicators(.never)
            .frame(height: CGFloat(height))
            .onChange(of: highlighted) { _, id in
                if let id { reader.scrollTo(id) }
            }
        }
    }

    private func groupView(_ group: RowGroup, selected: String?) -> some View {
        let _ = DiagnosticActivity.shared.count("AddProjectView.groupView")
        return VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: group.title)
                .t3Font(size: 12, weight: .medium)
                .foregroundStyle(palette.mutedForeground)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("add-project-group-\(group.id)")
            if let message = group.message {
                Text(verbatim: message)
                    .t3Font(size: 13)
                    .foregroundStyle(palette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 36, alignment: .leading)
                    .accessibilityIdentifier("add-project-message-\(group.id)")
            }
            ForEach(group.rows) { row in
                rowView(row, selected: row.id == selected).id(row.id)
            }
        }
    }

    private func rowView(_ row: Row, selected: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("AddProjectView.rowView")
        return Button {
            highlighted = row.id
            choose(row)
        } label: {
            HStack(spacing: 8) {
                icon(for: row)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(width: 16, height: 16)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        title(for: row)
                        Spacer(minLength: 0)
                        if registered(row) {
                            Text("Added")
                                .t3Font(size: 11, weight: .medium)
                                .foregroundStyle(palette.mutedForeground)
                                .padding(.horizontal, 6)
                                .frame(height: 16)
                                .background(palette.foreground.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                                .accessibilityIdentifier("add-project-added")
                        }
                    }
                    .frame(minHeight: 20)
                    subtitle(for: row)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
            .background(selected ? palette.itemHighlight : .clear, in: RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .disabled(submission != nil)
        .onHover { if $0 && submission == nil { highlighted = row.id } }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("add-project-\(row.id)")
    }

    @ViewBuilder
    private func icon(for row: Row) -> some View {
        let _ = DiagnosticActivity.shared.count("AddProjectView.icon")
        switch row {
        case .repository, .folder: LucideIcon(.folder)
        case .clone(let remote):
            if cloning == remote {
                LucideIcon(.loaderCircle).modifier(Spinning())
            } else {
                LucideIcon(.link)
            }
        case .browse: LucideIcon(.folderPlus)
        }
    }

    private func title(for row: Row) -> some View {
        let _ = DiagnosticActivity.shared.count("AddProjectView.title")
        let text: AttributedString = switch row {
        case .repository(let match):
            highlighted(match.repository.name, at: match.nameHighlights, size: 14)
        case .clone(let remote):
            AttributedString(cloning == remote ? String(localized: "Cloning…") : String(localized: "Clone with ghq get and add"))
        case .folder(let url):
            AttributedString(url.path == "/" ? "/" : url.lastPathComponent)
        case .browse:
            AttributedString(String(localized: "Browse for a folder…"))
        }
        return Text(text)
            .t3Font(size: 14)
            .foregroundStyle(palette.foreground)
            .lineLimit(1)
    }

    private func subtitle(for row: Row) -> some View {
        let _ = DiagnosticActivity.shared.count("AddProjectView.subtitle")
        let text: AttributedString = switch row {
        case .repository(let match):
            highlighted(match.repository.location, at: match.locationHighlights, size: 12)
        case .clone(let remote):
            AttributedString(Self.abbreviated(loadedCatalog?.destination(of: remote) ?? remote.relativePath))
        case .folder(let url):
            AttributedString(Self.abbreviated(url.path))
        case .browse:
            AttributedString(String(localized: "Choose a folder outside ghq"))
        }
        return Text(text)
            .t3Font(size: 12)
            .foregroundStyle(palette.mutedForeground.opacity(0.7))
            .lineLimit(1)
            .truncationMode(.head)
    }

    /// The typed characters a match found, in semibold with a primary-coloured underline.
    private func highlighted(_ text: String, at offsets: [Int], size: CGFloat) -> AttributedString {
        var result = AttributedString()
        let marked = Set(offsets)
        for (offset, character) in text.enumerated() {
            var piece = AttributedString(String(character))
            if marked.contains(offset) {
                piece.font = typography.font(size: size, weight: .semibold)
                piece.underlineStyle = Text.LineStyle(pattern: .solid, color: palette.primary)
            }
            result += piece
        }
        return result
    }

    private func registered(_ row: Row) -> Bool {
        switch row {
        case .repository(let match): isRegistered(match.repository.resolvedPath)
        case .folder(let url): isRegistered(url.resolvingSymlinksInPath().standardizedFileURL.path)
        case .clone, .browse: false
        }
    }

    private func footer(selected: Row?, navigable: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("AddProjectView.footer")
        return HStack(spacing: 12) {
            if cloning != nil {
                hint("Esc", stopping ? "Stopping clone…" : "Stop clone")
            } else {
                if navigable {
                    HStack(spacing: 4) {
                        key(Image(systemName: "arrow.up"))
                        key(Image(systemName: "arrow.down"))
                        Text("Navigate")
                    }
                }
                if let selected { hint("Enter", selected.id == "clone" ? "Clone" : selected.id == "browse" ? "Select" : "Add") }
                hint("Esc", "Close")
            }
            Spacer(minLength: 0)
        }
        .t3Font(size: 14, weight: .medium)
        .foregroundStyle(palette.mutedForeground)
        .lineLimit(1)
        .padding(.horizontal, 16)
        .frame(height: 41)
        .background(palette.commandFooterFill)
        .overlay(alignment: .top) { Rectangle().fill(palette.commandFooterBorder).frame(height: 1) }
    }

    private func key<Content: View>(_ content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("AddProjectView.key")
        return content
            .t3Font(size: 12, weight: .medium)
            .imageScale(.small)
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 4)
            .frame(minWidth: 20, minHeight: 20)
            .background(palette.foreground.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
    }

    private func hint(_ name: String, _ label: String) -> some View {
        let _ = DiagnosticActivity.shared.count("AddProjectView.hint")
        return HStack(spacing: 4) {
            key(Text(verbatim: name))
            Text(localized: label)
        }
    }

    private func move(_ step: Int) {
        let rows = sections.flatMap(\.rows)
        guard submission == nil, !rows.isEmpty else { return }
        let current = rows.firstIndex { $0.id == highlighted } ?? 0
        highlighted = rows[min(max(current + step, 0), rows.count - 1)].id
    }

    private func escape() {
        if cloning != nil {
            stopping = true
            submission?.cancel()
        } else if submission == nil {
            close()
        }
    }

    private func choose(_ row: Row) {
        guard submission == nil else { return }
        switch row {
        case .repository(let match): submit(.localFolder(URL(fileURLWithPath: match.repository.path, isDirectory: true)))
        case .folder(let url): submit(.localFolder(url))
        case .clone(let remote): submit(.ghq(remote), cloning: remote)
        case .browse: browsing = true
        }
    }

    private func submit(_ source: ProjectSource, cloning remote: GhqRemote? = nil) {
        guard submission == nil else { return }
        cloning = remote
        submission = Task {
            defer {
                submission = nil
                cloning = nil
                stopping = false
                searchFocused = true
            }
            do {
                try await open(source)
                close()
            } catch is CancellationError {
                // Escape stops a clone and leaves the URL to try again; a draft that moved on closes the dialog.
                if !stopping { close() }
            } catch {
                toasts.error(remote == nil ? String(localized: "Failed to add project") : String(localized: "Clone failed"),
                             error)
            }
        }
    }

    /// `~/…` for folders under the home folder.
    static func abbreviated(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

/// Turns the loader icon once a second, as T3 Code's `animate-spin`.
private struct Spinning: ViewModifier {
    @State private var turned = false

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("Spinning.body")
        content
            .rotationEffect(.degrees(turned ? 360 : 0))
            .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: turned)
            .onAppear { turned = true }
    }
}

/// Clones a prompt link's repository with `ghq get` into ghq's root, inside the link's review sheet.
struct GhqCloneView: View {
    let remote: GhqRemote
    let loadCatalog: () async throws -> GhqCatalog?
    let open: () async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var destination: String?
    @State private var submission: Task<Void, Never>?
    @State private var cancelling = false
    @State private var error: String?

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GhqCloneView.body")
        VStack(alignment: .leading, spacing: 14) {
            Text("Clone repository").t3Font(.title3, weight: .semibold)
            Text(verbatim: remote.argument)
                .textSelection(.enabled)
                .accessibilityIdentifier("prompt-link-clone-remote")
            VStack(alignment: .leading, spacing: 4) {
                Text("Destination folder").t3Font(.callout, weight: .medium)
                Text(verbatim: AddProjectView.abbreviated(destination ?? remote.relativePath))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("prompt-link-clone-destination")
            }
            if let error {
                Text(error)
                    .t3Font(.callout)
                    .foregroundStyle(.red)
                    .accessibilityIdentifier("project-clone-error")
            }
            if submission != nil {
                ProgressView(cancelling ? "Cancelling clone…" : "Cloning repository…")
                    .controlSize(.small)
                    .accessibilityIdentifier("project-clone-progress")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(cancelling)
                    .accessibilityIdentifier("cancel-project")
                Button("Clone", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(submission != nil)
                    .accessibilityIdentifier("confirm-project")
            }
            .padding(.top, 4)
        }
        .padding(22)
        .frame(width: 485)
        .interactiveDismissDisabled(submission != nil)
        .task {
            destination = (try? await loadCatalog())?.map { $0.destination(of: remote) }
        }
        .onDisappear { submission?.cancel() }
    }

    private func cancel() {
        if let submission {
            cancelling = true
            submission.cancel()
        } else {
            dismiss()
        }
    }

    private func submit() {
        guard submission == nil else { return }
        error = nil
        submission = Task {
            defer {
                submission = nil
                cancelling = false
            }
            do {
                try await open()
                dismiss()
            } catch is CancellationError {
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

import AppKit
import Carbon
import SwiftUI
import UniformTypeIdentifiers

struct WorkspaceFileLineReveal: Equatable {
    let target: WorkspaceFileTarget
    let line: Int
    let id = UUID()

    func range(in text: NSString) -> NSRange? {
        guard line > 0 else { return nil }
        var start = 0
        for number in 1...line {
            let end = text.range(of: "\n", options: .literal, range: NSRange(location: start, length: text.length - start))
            if number == line {
                let limit = end.location == NSNotFound ? text.length : end.location
                let cr = limit > start && text.character(at: limit - 1) == 13
                return NSRange(location: start, length: limit - start - (cr ? 1 : 0))
            }
            guard end.location != NSNotFound else { return nil }
            start = NSMaxRange(end)
        }
        return nil
    }
}

/// The Files surface: the explorer alone, or an open file with the explorer on its right (FilePreviewPanel.tsx).
struct WorkspaceFilesView: View {
    let location: WorkspaceFilesLocation
    let saves: WorkspaceFileSaves
    let pasteboard: NSPasteboard
    let activeLocation: () -> WorkspaceFilesLocation?
    let canAddToComposer: Bool
    let addToComposer: (WorkspaceFileTarget) throws -> Void
    let beginMentionDrag: (WorkspaceFileTarget) -> NSItemProvider?
    @Binding var selection: String?
    var lineReveal: WorkspaceFileLineReveal? = nil
    /// The first breadcrumb. Without it, the checkout folder's name is shown.
    var projectName: String? = nil

    @State private var tree: Result<WorkspaceFileTree, Error>?
    @State private var loadingTree = false
    @State private var treeVersion = 0
    @State private var expanded: Set<String> = []
    @State private var query = ""
    @State private var refreshing = 0
    /// A folder reached from a breadcrumb: its path bar shows above the explorer while no file is open.
    @State private var folderView: String?
    /// The deepest path the breadcrumbs show; going up to one of its folders keeps the crumbs below it.
    @State private var trail: String?
    @State private var trailEndsWithFile = false
    @State private var highlightedFolder: String?
    @State private var openedFromTree: String?
    @State private var reveal: TreeReveal?
    @State private var chromeHeight: CGFloat = FileSurfaceChromeHeight.defaultValue
    @State private var resizeStart: Double?
    @State private var resizedWidth: Double?
    @State private var showingUnsaved = false
    @State private var searchHovering = false
    @FocusState private var searchFocused: Bool
    @State private var recovery: WorkspaceFileSaveSession?
    @State private var mentionError: String?
    @AppStorage("files-explorer-open") private var showingExplorer = true
    @AppStorage("files-explorer-width") private var storedExplorerWidth = 256.0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private struct TreeReveal: Equatable {
        let path: String
        let id = UUID()
    }

    private struct RevealRequest: Equatable {
        let reveal: TreeReveal?
        let treeVersion: Int
    }

    static func saveFocusedFile(in window: NSWindow) -> Bool {
        guard let editor = window.firstResponder as? NSTextView,
              let coordinator = editor.delegate as? FileTextView.Coordinator,
              let session = coordinator.saveSession, editor.isEditable, session.isEditable else { return false }
        session.flush()
        return true
    }

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    private var target: WorkspaceFileTarget? {
        selection.map { WorkspaceFileTarget(location: location, path: $0) }
    }

    private var loadedTree: WorkspaceFileTree? {
        guard case let .success(tree) = tree else { return nil }
        return tree
    }

    private var searching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayName: String {
        projectName ?? URL(fileURLWithPath: location.directory).lastPathComponent
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilesView.body")
        VStack(spacing: 0) {
            if let mentionError {
                FileSurfaceNotice(message: mentionError, tone: .warning, id: "files-mention-error") { EmptyView() }
            }
            GeometryReader { geometry in
                let width = explorerWidth(in: geometry.size.width)
                let fileOpen = target != nil
                let explorerShown = !fileOpen || showingExplorer
                // The explorer keeps one place in the hierarchy so its scroll position survives opening files.
                ZStack(alignment: .topTrailing) {
                    if let target {
                        WorkspaceFilePreviewView(
                            target: target, saves: saves, pasteboard: pasteboard, refreshing: refreshing,
                            lineReveal: lineReveal?.target == target ? lineReveal : nil,
                            activeTarget: { activeLocation() == location ? self.target : nil },
                            explorerReserve: showingExplorer ? width : 0,
                            showingExplorer: $showingExplorer,
                            breadcrumbs: breadcrumbs(current: target.path, file: target),
                            openFile: { openFile($0) }
                        )
                        .id(target)
                    } else if let folderView {
                        VStack(spacing: 0) {
                            FileSurfaceHeader {
                                breadcrumbs(current: folderView, file: nil)
                            } actions: {
                                FileOpenInButton(location: location, path: folderView, isFolder: true,
                                                 canAct: { activeLocation() == location },
                                                 failed: { mentionError = $0 })
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    explorer
                        .frame(width: fileOpen ? width : geometry.size.width)
                        .frame(maxHeight: .infinity)
                        .background(palette.canvas)
                        .overlay(alignment: .leading) {
                            if fileOpen { resizeHandle(width: width, rowWidth: geometry.size.width) }
                        }
                        .padding(.top, fileOpen ? chromeHeight : folderView == nil ? 0 : FileSurfaceChromeHeight.defaultValue)
                        .opacity(explorerShown ? 1 : 0)
                        .allowsHitTesting(explorerShown)
                        .disabled(!explorerShown)
                        .accessibilityHidden(!explorerShown)
                }
                .onPreferenceChange(FileSurfaceChromeHeight.self) { chromeHeight = $0 }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("files-panel")
        .alert("Recover unsaved edits?", isPresented: Binding(
            get: { recovery != nil }, set: { if !$0 { recovery = nil } }
        ), presenting: recovery) { session in
            Button("Copy Contents") {
                guard let text = session.draft?.text else { return }
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
            }
            .accessibilityIdentifier("files-recovery-copy")
            Button("Discard Edits", role: .destructive) { session.discard() }
                .accessibilityIdentifier("files-recovery-discard")
            Button("Cancel", role: .cancel) {}
        } message: { session in
            Text("The unsaved edits belong to \(session.target.fullPath). Discarding them removes the draft.")
        }
        .onChange(of: selection, initial: true) { _, path in
            guard let path else { return }
            folderView = nil
            highlightedFolder = nil
            trail = path
            trailEndsWithFile = true
            if openedFromTree != path { revealInTree(path, including: false) }
            openedFromTree = nil
        }
        .task(id: refreshing) {
            mentionError = nil
            loadingTree = true
            saves.recoverMovedDrafts(in: location)
            let directory = location.directory
            do {
                let result = try await loadWorkspaceFiles { try WorkspaceFiles(directory: directory).tree() }
                try Task.checkCancellation()
                tree = .success(result)
            } catch {
                if !Task.isCancelled { tree = .failure(error) }
            }
            if !Task.isCancelled {
                loadingTree = false
                treeVersion += 1
            }
        }
    }

    // MARK: Explorer

    private var explorer: some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilesView.explorer")
        return VStack(spacing: 0) {
            treeHeader
            switch tree {
            case .none:
                treeMessage("Loading files…")
                Spacer(minLength: 0)
            case .failure(let error):
                Button { refreshing += 1 } label: {
                    Text(String(localized: "\(error.localizedDescription) Click to retry."))
                        .t3Font(size: 12)
                        .lineSpacing(3)
                        .foregroundStyle(palette.destructive)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("files-tree-error")
                Spacer(minLength: 0)
            case .success(let tree):
                if tree.truncated {
                    treeMessage("Only part of this file tree is shown.")
                        .accessibilityIdentifier("files-tree-limit")
                }
                treeRows(tree)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// Refresh, search and expand-all on one 40pt row (FileBrowserPanel.tsx).
    private var treeHeader: some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilesView.treeHeader")
        return HStack(spacing: 4) {
            Button { refreshing += 1 } label: {
                FileSpinningGlyph(glyph: .refreshCw, size: 14, spinning: loadingTree)
            }
            .buttonStyle(T3IconButtonStyle(size: 24))
            .help(Text(localized: loadingTree ? "Refreshing…" : "Refresh files"))
            .accessibilityLabel(Text(localized: "Refresh workspace files"))
            .accessibilityIdentifier("files-refresh")
            TextField("Search files", text: $query)
                .textFieldStyle(.plain)
                .t3Font(size: 14)
                .focused($searchFocused)
                .padding(.horizontal, 9)
                .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
                // Ghost input group: muted fill on hover, ring while focused.
                .background(searchHovering && !searchFocused ? palette.muted.opacity(0.4) : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    if searchFocused {
                        RoundedRectangle(cornerRadius: 8).strokeBorder(palette.ring.opacity(0.24), lineWidth: 3)
                        RoundedRectangle(cornerRadius: 8).strokeBorder(palette.ring)
                    }
                }
                .onHover { searchHovering = $0 }
                .accessibilityLabel(Text(String(localized: "Search \(displayName) files")))
                .accessibilityIdentifier("files-search")
                .onSubmit {
                    if let match = loadedTree?.matching(query).first(where: { $0.kind == .file }) {
                        openFile(match.path, fromTree: true)
                    }
                }
                .onExitCommand {
                    if query.isEmpty { searchFocused = false } else { query = "" }
                }
            if let tree = loadedTree, case let folders = tree.folderPaths, !folders.isEmpty {
                let allOpen = folders.allSatisfy(expanded.contains)
                let label = allOpen ? "Collapse all folders" : "Expand all folders"
                Button {
                    if allOpen { expanded.removeAll() } else { expanded.formUnion(folders) }
                } label: {
                    LucideIcon(allOpen ? .chevronsDownUp : .chevronsUpDown, size: 14)
                }
                .buttonStyle(T3IconButtonStyle(size: 24))
                .help(Text(localized: label))
                .accessibilityLabel(Text(localized: label))
                .accessibilityIdentifier(allOpen ? "files-collapse-all" : "files-expand-all")
            }
            unsavedFilesButton
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        .overlay(alignment: .bottom) { palette.border.opacity(0.6).frame(height: 1) }
    }

    /// Drafts that could not be saved, here or in a checkout that moved. Shown only while there are any.
    @ViewBuilder
    private var unsavedFilesButton: some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilesView.unsavedFilesButton")
        let unsaved = saves.pendingFiles(for: location.threadID)
        if !unsaved.isEmpty {
            Button { showingUnsaved.toggle() } label: {
                LucideIcon(.filePen, size: 14)
            }
            .buttonStyle(T3IconButtonStyle(size: 24, active: showingUnsaved))
            .help(Text(localized: "Unsaved Files"))
            .accessibilityLabel(Text(localized: "Unsaved Files"))
            .accessibilityIdentifier("files-unsaved-files")
            .t3Popup(isPresented: $showingUnsaved, placement: T3PopupPlacement(align: .end)) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(unsaved, id: \.target) { session in
                        let here = session.target.location == location
                        let name = here ? session.target.path : session.target.fullPath
                        Button {
                            showingUnsaved = false
                            if here { openFile(session.target.path) } else { recovery = session }
                        } label: {
                            HStack(spacing: 8) {
                                FileEntryIcon(path: session.target.path, kind: .file, size: 16)
                                Text(verbatim: name).lineLimit(1).truncationMode(.middle)
                            }
                        }
                        .help(name)
                        .accessibilityIdentifier("files-unsaved-row-" + name)
                    }
                }
                .buttonStyle(T3MenuRowStyle())
                .padding(4)
                .frame(minWidth: 200, maxWidth: 360, alignment: .leading)
                .t3PopupSurface()
            }
        }
    }

    private func treeMessage(_ message: String) -> some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilesView.treeMessage")
        return Text(localized: message)
            .t3Font(size: 12)
            .foregroundStyle(palette.mutedForeground)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
    }

    private func treeRows(_ tree: WorkspaceFileTree) -> some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilesView.treeRows")
        let rows = tree.rows(expanded: expanded, query: query)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if rows.isEmpty {
                        Text(searching ? "No matching files." : "No files in this folder.")
                            .t3Font(size: 12)
                            .foregroundStyle(palette.mutedForeground)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 12)
                    }
                    ForEach(rows) { row in
                        fileRow(row).id(row.id)
                    }
                }
                .padding(4)
            }
            .task(id: RevealRequest(reveal: reveal, treeVersion: treeVersion)) {
                guard let reveal else { return }
                await Task.yield()
                guard rows.contains(where: { $0.id == reveal.path }) else { return }
                proxy.scrollTo(reveal.path, anchor: .center)
                self.reveal = nil
            }
        }
    }

    private func fileRow(_ row: WorkspaceFileTreeRow) -> some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilesView.fileRow")
        let entry = row.entry
        let file = WorkspaceFileTarget(location: location, path: entry.path)
        let selected = entry.path == selection || (selection == nil && entry.path == highlightedFolder)
        return FileTreeRowView(row: row, selected: selected,
                               hasDraft: entry.kind == .file && saves.hasDraft(for: file)) {
            switch entry.kind {
            case .folder:
                if searching {
                    query = ""
                    revealInTree(entry.path, including: true)
                } else if expanded.remove(entry.path) == nil {
                    expanded.insert(entry.path)
                }
            case .file:
                openFile(entry.path, fromTree: true)
            case .link:
                break
            }
        }
        .disabled(entry.kind == .link)
        .help(entry.kind == .link ? String(localized: "Symbolic link") : entry.path)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("files-row-" + entry.path)
        .contextMenu {
            if entry.kind != .link {
                treeMenu(entry)
            }
        }
        .onDrag {
            guard entry.kind != .link, activeLocation() == file.location else { return NSItemProvider() }
            return beginMentionDrag(file) ?? NSItemProvider()
        }
    }

    /// The row menu of fileContextMenu.ts plus the tree's mention actions.
    @ViewBuilder
    private func treeMenu(_ entry: WorkspaceFileEntry) -> some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilesView.treeMenu")
        let file = WorkspaceFileTarget(location: location, path: entry.path)
        Button("Open") { openExternally(entry.path, with: nil, reveal: false) }
            .accessibilityIdentifier("files-tree-open")
        Button("Reveal in Finder") { openExternally(entry.path, with: nil, reveal: true) }
            .accessibilityIdentifier("files-tree-reveal")
        if entry.kind == .file {
            FileOpenWithMenu(url: URL(fileURLWithPath: file.fullPath)) { app in
                openExternally(entry.path, with: app, reveal: false)
            }
        }
        // T3 Code 0.1.13 FileBrowserPanel.tsx: Copy path copies the full path, before Copy mention.
        Button("Copy path") {
            performMentionAction(for: file, fromPreview: false) {
                pasteboard.clearContents()
                guard pasteboard.setString(file.fullPath, forType: .string) else {
                    throw WorkspaceError("Failed to copy path.")
                }
            }
        }
        .accessibilityIdentifier("files-tree-copy-path")
        mentionActions(for: file, fromPreview: false)
    }

    private func explorerWidth(in rowWidth: CGFloat) -> CGFloat {
        clampedExplorerWidth(resizedWidth ?? storedExplorerWidth, rowWidth: rowWidth)
    }

    /// FileExplorerPane.tsx: 160 to min(560, row − 256).
    private func clampedExplorerWidth(_ width: Double, rowWidth: CGFloat) -> CGFloat {
        let maximum = max(160, min(560, rowWidth - 256))
        return min(max(CGFloat(width), 160), maximum)
    }

    private func resizeHandle(width: CGFloat, rowWidth: CGFloat) -> some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilesView.resizeHandle")
        return palette.border.opacity(0.6)
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        (hovering ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = resizeStart ?? Double(width)
                                resizeStart = start
                                resizedWidth = Double(clampedExplorerWidth(start - value.translation.width,
                                                                           rowWidth: rowWidth))
                            }
                            .onEnded { _ in
                                if let resizedWidth { storedExplorerWidth = resizedWidth }
                                resizeStart = nil
                                resizedWidth = nil
                            }
                    )
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(localized: "Resize file explorer"))
                    .accessibilityValue(Text(verbatim: "\(Int(width))"))
                    .accessibilityAdjustableAction { direction in
                        let step: Double = direction == .increment ? 16 : direction == .decrement ? -16 : 0
                        storedExplorerWidth = Double(clampedExplorerWidth(Double(width) + step, rowWidth: rowWidth))
                    }
                    .accessibilityIdentifier("files-explorer-resize")
            }
    }

    // MARK: Breadcrumbs and navigation

    private func breadcrumbs(current: String, file: WorkspaceFileTarget?) -> FileBreadcrumbsView {
        let kept = WorkspaceFileBreadcrumb.retainedTrail(trail, for: current)
        return FileBreadcrumbsView(
            projectName: displayName, trail: kept ?? current,
            endsWithFile: kept == nil ? file != nil : trailEndsWithFile,
            current: current, currentFile: file?.path, tree: tree,
            navigate: navigateToFolder, openFile: { openFile($0) }, retry: { refreshing += 1 },
            fileActions: file.map { file in
                FileCrumbActions(copyPath: { copy(file.path) }, mention: mentionActions(for: file, fromPreview: true))
            }
        )
    }

    /// A folder crumb shows that folder in the explorer, as T3 opens a folder view. The file can be reopened
    /// from the crumb kept after it.
    private func navigateToFolder(_ path: String) {
        if WorkspaceFileBreadcrumb.retainedTrail(trail, for: path) == nil {
            trail = path
            trailEndsWithFile = false
        }
        openedFromTree = nil
        folderView = path
        selection = nil
        query = ""
        highlightedFolder = path.isEmpty ? nil : path
        if !path.isEmpty { revealInTree(path, including: true) }
    }

    private func openFile(_ path: String, fromTree: Bool = false) {
        openedFromTree = fromTree ? path : nil
        selection = path
    }

    /// Opens the folders above a path (and the folder itself) and scrolls the explorer to it.
    private func revealInTree(_ path: String, including: Bool) {
        expanded.formUnion(WorkspaceFilePath.ancestors(of: path))
        if including { expanded.insert(path) }
        reveal = TreeReveal(path: path)
    }

    // MARK: Actions

    private func openExternally(_ path: String, with app: URL?, reveal: Bool) {
        guard activeLocation() == location else { return }
        do {
            let url = try WorkspaceFiles(directory: location.directory).itemURL(path)
            if reveal {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else if let app {
                NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
            } else if !NSWorkspace.shared.open(url) {
                throw WorkspaceError("The default app could not open this file.")
            }
            mentionError = nil
        } catch {
            mentionError = error.localizedDescription
        }
    }

    private func copy(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func mentionActions(for file: WorkspaceFileTarget, fromPreview: Bool) -> FileMentionMenuItems {
        FileMentionMenuItems(idPrefix: fromPreview ? "files-preview" : "files-tree", canAdd: canAddToComposer,
                             copy: {
            performMentionAction(for: file, fromPreview: fromPreview) {
                let mention = try file.composerMention()
                pasteboard.clearContents()
                guard pasteboard.setString(mention, forType: .string) else {
                    throw WorkspaceError("Failed to copy file mention.")
                }
            }
        }, add: {
            performMentionAction(for: file, fromPreview: fromPreview) {
                try addToComposer(file)
            }
        })
    }

    private func performMentionAction(for file: WorkspaceFileTarget, fromPreview: Bool,
                                      _ action: () throws -> Void) {
        guard activeLocation() == file.location, !fromPreview || target == file else { return }
        do {
            try action()
            mentionError = nil
        } catch {
            mentionError = error.localizedDescription
        }
    }
}

private struct FileSurfaceChromeHeight: PreferenceKey {
    static let defaultValue: CGFloat = 40

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        DiagnosticActivity.shared.count("FileSurfaceChromeHeight.reduce")
        value = nextValue()
    }
}

private struct FileMentionMenuItems: View {
    let idPrefix: String
    let canAdd: Bool
    let copy: () -> Void
    let add: () -> Void

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FileMentionMenuItems.body")
        Button("Copy mention", action: copy)
            .accessibilityIdentifier(idPrefix + "-copy-mention")
        Button("Add to chat", action: add)
            .disabled(!canAdd)
            .accessibilityIdentifier(idPrefix + "-add-to-composer")
    }
}

/// Explorer row (pierre-tree-theme.ts): 12pt text, gray 12% selection and 7% hover, radius 6.
private struct FileTreeRowView: View {
    let row: WorkspaceFileTreeRow
    let selected: Bool
    let hasDraft: Bool
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FileTreeRowView.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let entry = row.entry
        Button(action: action) {
            HStack(spacing: 6) {
                Group {
                    if entry.kind == .folder {
                        LucideIcon(.chevronRight, size: 12)
                            .rotationEffect(.degrees(row.isExpanded ? 90 : 0))
                            .foregroundStyle(palette.mutedForeground)
                    } else {
                        FileEntryIcon(path: entry.path, kind: entry.kind)
                    }
                }
                .frame(width: 16, height: 16)
                Text(verbatim: entry.name)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if hasDraft {
                    Circle().fill(palette.warning).frame(width: 5, height: 5)
                        .accessibilityLabel("Unsaved")
                }
                Spacer(minLength: 0)
            }
            .t3Font(size: 12)
            .foregroundStyle(palette.foreground)
            .padding(.leading, CGFloat(4 + min(row.depth, 24) * 12))
            .padding(.trailing, 8)
            .frame(height: 24)
            .background(selected ? palette.foreground.opacity(0.12) : hovering ? palette.foreground.opacity(0.07) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// File-type glyphs in the colors of T3's tree icons (pierre-icons.ts, PierreEntryIcon.tsx).
struct FileEntryIcon: View {
    let path: String
    let kind: WorkspaceFileEntry.Kind
    var size: CGFloat = 14
    @Environment(\.colorScheme) private var colorScheme

    private enum Tint {
        case gray, blue, yellow, orange, green, pink, purple, magenta, cyan, red

        func color(dark: Bool) -> Color {
            switch self {
            case .gray: Color(hex: dark ? 0xADADB1 : 0x84848A)
            case .blue: Color(hex: dark ? 0x69B1FF : 0x1A85D4)
            case .yellow: Color(hex: dark ? 0xFFD452 : 0xD5A910)
            case .orange: Color(hex: dark ? 0xFFA359 : 0xD47628)
            case .green: Color(hex: dark ? 0x5ECC71 : 0x199F43)
            case .pink: Color(hex: dark ? 0xFF678D : 0xD32A61)
            case .purple: Color(hex: dark ? 0x9D6AFB : 0x693ACF)
            case .magenta: Color(hex: dark ? 0xD568EA : 0xA631BE)
            case .cyan: Color(hex: dark ? 0x68CDF2 : 0x1CA1C7)
            case .red: Color(hex: dark ? 0xFF6762 : 0xD52C36)
            }
        }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FileEntryIcon.body")
        let style = Self.style(path: path, kind: kind)
        LucideIcon(style.glyph, size: size)
            .foregroundStyle(style.tint.color(dark: colorScheme == .dark))
    }

    private static func style(path: String, kind: WorkspaceFileEntry.Kind) -> (glyph: LucideGlyph, tint: Tint) {
        switch kind {
        case .folder: return (.folder, .gray)
        case .link: return (.link, .gray)
        case .file: break
        }
        let name = (path as NSString).lastPathComponent.lowercased()
        switch name {
        case "dockerfile": return (.fileCode, .blue)
        case "makefile": return (.fileTerminal, .green)
        case "package.json": return (.braces, .red)
        default: break
        }
        switch (name as NSString).pathExtension {
        case "ts", "tsx", "mts", "cts", "py", "c", "h", "cc", "cpp", "hpp", "cs", "java", "kt", "kts", "dart":
            return (.fileCode, .blue)
        case "js", "jsx", "mjs", "cjs": return (.fileCode, .yellow)
        case "swift", "rs", "m", "mm", "zig": return (.fileCode, .orange)
        case "go": return (.fileCode, .cyan)
        case "rb", "erb": return (.fileCode, .red)
        case "php", "css", "less", "wasm", "tf": return (.fileCode, .purple)
        case "scss", "sass", "graphql", "gql": return (.fileCode, .pink)
        case "vue", "diff", "patch": return (.fileCode, .green)
        case "html", "htm", "xml", "xsd", "xsl", "xslt", "plist": return (.codeXml, .orange)
        case "json", "jsonc", "json5": return (.braces, .orange)
        case "yml", "yaml": return (.fileCode, .red)
        case "toml", "ini", "cfg", "conf", "env", "lock", "editorconfig": return (.fileCog, .gray)
        case "md", "mdx", "markdown", "mdown", "mkd": return (.fileText, .green)
        case "doc", "docx", "odt", "rtf": return (.fileText, .blue)
        case "sh", "bash", "zsh", "fish", "command": return (.fileTerminal, .green)
        case "csv", "tsv", "xls", "xlsx", "ods": return (.fileSpreadsheet, .green)
        case "pdf": return (.fileType, .red)
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "ico", "icns", "heic", "heif", "tif", "tiff", "avif":
            return (.image, .pink)
        case "svg": return (.image, .orange)
        case "mp4", "mov", "m4v", "webm", "mkv", "avi": return (.film, .magenta)
        case "zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "jar": return (.fileArchive, .orange)
        case "sqlite", "sqlite3", "db": return (.database, .magenta)
        case "txt", "log", "text": return (.fileText, .gray)
        default: return (.file, .gray)
        }
    }
}

private struct FileOpenWithMenu: View {
    let url: URL
    let open: (URL) -> Void

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FileOpenWithMenu.body")
        if let app = NSWorkspace.shared.urlForApplication(toOpen: url) {
            Menu("Open with") {
                Button(FileOpenInChoice.name(of: app)) { open(app) }
            }
            .accessibilityIdentifier("files-tree-open-with")
        }
    }
}

/// A refresh or loading glyph that turns while work runs.
private struct FileSpinningGlyph: View {
    let glyph: LucideGlyph
    let size: CGFloat
    let spinning: Bool
    @State private var angle = 0.0

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FileSpinningGlyph.body")
        LucideIcon(glyph, size: size)
            .rotationEffect(.degrees(angle))
            .onAppear { if spinning { spin() } }
            .onChange(of: spinning) { _, spinning in
                if spinning { spin() } else { withAnimation(.easeOut(duration: 0.2)) { angle = 0 } }
            }
    }

    private func spin() {
        angle = 0
        withAnimation(.linear(duration: 1).repeatForever(autoreverses: false)) { angle = 360 }
    }
}

/// Header row shared by the open file and a folder: 40pt, 12pt padding, 8pt gaps, hairline at 60% (fileSurfaceChrome.tsx).
private struct FileSurfaceHeader<Leading: View, Actions: View>: View {
    @ViewBuilder var leading: Leading
    @ViewBuilder var actions: Actions
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FileSurfaceHeader.body")
        HStack(spacing: 8) {
            leading.frame(maxWidth: .infinity, alignment: .leading)
            actions
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .overlay(alignment: .bottom) {
            T3Palette(colorScheme, t3Themes).border.opacity(0.6).frame(height: 1)
        }
    }
}

/// An 11pt strip below the header: read-only state, save problems and action errors.
private struct FileSurfaceNotice<Trailing: View>: View {
    enum Tone { case muted, warning }

    let message: String
    let tone: Tone
    let id: String
    @ViewBuilder var trailing: Trailing
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FileSurfaceNotice.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 8) {
            Text(verbatim: message)
                .t3Font(size: 11)
                .foregroundStyle(tone == .warning ? palette.warning : palette.mutedForeground)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier(id)
            trailing
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(tone == .warning ? palette.warning.opacity(0.08) : .clear)
        .overlay(alignment: .bottom) {
            (tone == .warning ? palette.warning.opacity(0.2) : palette.border).frame(height: 1)
        }
    }
}

/// Proposes at most `maximum` points so a one-line label truncates (`max-w-40 truncate`).
private struct CappedWidth: Layout {
    let maximum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        DiagnosticActivity.shared.count("CappedWidth.sizeThatFits")
        guard let subview = subviews.first else { return .zero }
        let width = min(subview.sizeThatFits(.unspecified).width, maximum, proposal.width ?? .infinity)
        return subview.sizeThatFits(ProposedViewSize(width: width, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        DiagnosticActivity.shared.count("CappedWidth.placeSubviews")
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

private struct FileCrumbActions {
    let copyPath: () -> Void
    let mention: FileMentionMenuItems
}

/// Path bar (FileBreadcrumbs.tsx): project name, folders and file, with a contents menu behind each chevron.
private struct FileBreadcrumbsView: View {
    let projectName: String
    let trail: String
    let endsWithFile: Bool
    let current: String
    let currentFile: String?
    let tree: Result<WorkspaceFileTree, Error>?
    let navigate: (String) -> Void
    let openFile: (String) -> Void
    let retry: () -> Void
    let fileActions: FileCrumbActions?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FileBreadcrumbsView.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let crumbs = WorkspaceFileBreadcrumb.trail(projectName: projectName, path: trail, endsWithFile: endsWithFile)
        let currentIndex = crumbs.lastIndex { $0.path == current } ?? crumbs.count - 1
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(crumbs.indices, id: \.self) { index in
                        HStack(spacing: 0) {
                            crumb(crumbs[index], index: index, currentIndex: currentIndex, palette: palette)
                            if index < crumbs.count - 1 {
                                FileBreadcrumbChevron(crumb: crumbs[index], projectName: projectName,
                                                      currentFile: currentFile, tree: tree,
                                                      openFile: openFile, retry: retry)
                            }
                        }
                        .id(index)
                    }
                }
                .t3Font(size: 12)
                .frame(maxHeight: .infinity)
            }
            .onAppear { scroll(proxy, last: crumbs.count - 1, current: currentIndex) }
            .onChange(of: "\(trail)\n\(current)") {
                scroll(proxy, last: crumbs.count - 1, current: currentIndex)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(localized: "File path"))
    }

    /// Shows the deepest crumb when it fits, but never at the cost of the current one.
    private func scroll(_ proxy: ScrollViewProxy, last: Int, current: Int) {
        Task { @MainActor in
            proxy.scrollTo(last, anchor: .trailing)
            proxy.scrollTo(current)
        }
    }

    @ViewBuilder
    private func crumb(_ crumb: WorkspaceFileBreadcrumb, index: Int, currentIndex: Int, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("FileBreadcrumbsView.crumb")
        let tooltip = crumb.path.isEmpty ? projectName : crumb.path
        let identifier = crumb.kind == .project ? "files-breadcrumb-root"
            : crumb.kind == .file && index == currentIndex ? "files-breadcrumb-file" : "files-breadcrumb-" + crumb.path
        if index == currentIndex {
            CappedWidth(maximum: 160) {
                Text(verbatim: crumb.label)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 2)
            .help(tooltip)
            .accessibilityIdentifier(identifier)
            .contextMenu {
                if let fileActions, crumb.kind == .file {
                    Button("Copy path", action: fileActions.copyPath)
                        .accessibilityIdentifier("files-copy-path")
                    fileActions.mention
                }
            }
        } else {
            Button {
                if crumb.kind == .file { openFile(crumb.path) } else { navigate(crumb.path) }
            } label: {
                CappedWidth(maximum: 160) {
                    Text(verbatim: crumb.label).lineLimit(1).truncationMode(.tail)
                }
            }
            .buttonStyle(FileCrumbButtonStyle(color: index > currentIndex
                ? palette.mutedForeground.opacity(0.7) : palette.mutedForeground))
            .help(tooltip)
            .accessibilityIdentifier(identifier)
        }
    }
}

private struct FileCrumbButtonStyle: ButtonStyle {
    let color: Color

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("FileCrumbButtonStyle.makeBody")
        Chrome(configuration: configuration, color: color)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let color: Color
        @State private var hovering = false
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.t3Themes) private var t3Themes

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            let palette = T3Palette(colorScheme, t3Themes)
            configuration.label
                .foregroundStyle(hovering ? palette.foreground : color)
                .padding(.horizontal, 2)
                .background(hovering ? palette.accentFill : .clear, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

/// The 16×20 chevron after a crumb; it lists that folder and can browse below it without leaving the menu.
private struct FileBreadcrumbChevron: View {
    let crumb: WorkspaceFileBreadcrumb
    let projectName: String
    let currentFile: String?
    let tree: Result<WorkspaceFileTree, Error>?
    let openFile: (String) -> Void
    let retry: () -> Void
    @State private var open = false
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FileBreadcrumbChevron.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let lit = open || hovering
        Button { open.toggle() } label: {
            LucideIcon(.chevronRight, size: 14)
                .foregroundStyle(lit ? palette.foreground : palette.mutedForeground.opacity(0.6))
                .frame(width: 16, height: 20)
                .background(lit ? palette.accentFill : .clear, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 2)
        .onHover { hovering = $0 }
        .help(Text(String(localized: "Browse \(crumb.label)")))
        .accessibilityLabel(Text(String(localized: "Browse \(crumb.label)")))
        .accessibilityIdentifier("files-breadcrumb-browse-" + (crumb.path.isEmpty ? "root" : crumb.path))
        .t3Popup(isPresented: $open, placement: T3PopupPlacement(align: .start)) {
            FileBreadcrumbMenu(root: crumb.path, projectName: projectName, currentFile: currentFile, tree: tree,
                               openFile: openFile, retry: retry, dismiss: { open = false })
        }
    }
}

private struct FileBreadcrumbMenu: View {
    /// The crumb's folder; the menu does not go above it.
    let root: String
    let projectName: String
    let currentFile: String?
    let tree: Result<WorkspaceFileTree, Error>?
    let openFile: (String) -> Void
    let retry: () -> Void
    let dismiss: () -> Void
    @State private var directory: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(root: String, projectName: String, currentFile: String?, tree: Result<WorkspaceFileTree, Error>?,
         openFile: @escaping (String) -> Void, retry: @escaping () -> Void, dismiss: @escaping () -> Void) {
        self.root = root
        self.projectName = projectName
        self.currentFile = currentFile
        self.tree = tree
        self.openFile = openFile
        self.retry = retry
        self.dismiss = dismiss
        _directory = State(initialValue: root)
    }

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    private var parent: String? {
        guard directory != root, let parent = WorkspaceFilePath.parent(of: directory),
              root.isEmpty || parent == root || parent.hasPrefix(root + "/") else { return nil }
        return parent
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FileBreadcrumbMenu.body")
        VStack(alignment: .leading, spacing: 0) {
            if let parent {
                Button { directory = parent } label: {
                    row(.arrowLeft, String(localized: "Back to \(parent.isEmpty ? projectName : (parent as NSString).lastPathComponent)"))
                }
                .accessibilityIdentifier("files-breadcrumb-back")
                separator
            }
            entries
        }
        .buttonStyle(T3MenuRowStyle())
        .padding(4)
        .frame(minWidth: 200, maxWidth: 320, alignment: .leading)
        .t3PopupSurface()
        .background {
            // The left arrow goes back up a folder, wherever the keyboard focus is.
            WindowKeyMonitor { event, _ in
                guard Int(event.keyCode) == kVK_LeftArrow, let parent,
                      event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
                directory = parent
                return true
            }
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var entries: some View {
        let _ = DiagnosticActivity.shared.count("FileBreadcrumbMenu.entries")
        switch tree {
        case .none:
            Button {} label: {
                HStack(spacing: 8) {
                    FileSpinningGlyph(glyph: .loaderCircle, size: 16, spinning: true)
                    Text("Loading folder…")
                }
            }
            .disabled(true)
        case .failure:
            Button(action: retry) { row(.refreshCw, String(localized: "Retry loading folder")) }
        case .success(let tree):
            let children = tree.children(of: directory)
            if !tree.containsFolder(directory) {
                note("This folder is no longer available.")
            } else if children.isEmpty {
                note(tree.truncated ? "No entries from this folder are available in the partial workspace index."
                                    : "This folder is empty.")
            } else if children.count > 12 {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) { ForEach(children) { item($0) } }
                }
                .frame(height: 336)
            } else {
                ForEach(children) { item($0) }
            }
            if tree.truncated {
                separator
                note("Some workspace entries are not shown.")
            }
        }
    }

    private func item(_ entry: WorkspaceFileEntry) -> some View {
        let _ = DiagnosticActivity.shared.count("FileBreadcrumbMenu.item")
        return Button {
            if entry.kind == .folder {
                directory = entry.path
            } else {
                dismiss()
                openFile(entry.path)
            }
        } label: {
            HStack(spacing: 8) {
                FileEntryIcon(path: entry.path, kind: entry.kind, size: 16)
                Text(verbatim: entry.name)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if entry.kind == .folder {
                    LucideIcon(.chevronRight, size: 16).foregroundStyle(palette.mutedForeground)
                } else if entry.path == currentFile {
                    LucideIcon(.check, size: 16)
                }
            }
        }
        .help(entry.path)
        .accessibilityAddTraits(entry.path == currentFile ? .isSelected : [])
        .accessibilityIdentifier("files-breadcrumb-entry-" + entry.path)
    }

    private func row(_ glyph: LucideGlyph, _ title: String) -> some View {
        let _ = DiagnosticActivity.shared.count("FileBreadcrumbMenu.row")
        return HStack(spacing: 8) {
            LucideIcon(glyph, size: 16).foregroundStyle(palette.mutedForeground)
            Text(verbatim: title).lineLimit(1).truncationMode(.tail)
        }
    }

    private func note(_ message: String) -> some View {
        let _ = DiagnosticActivity.shared.count("FileBreadcrumbMenu.note")
        return Button {} label: { Text(localized: message) }
            .disabled(true)
    }

    private var separator: some View {
        let _ = DiagnosticActivity.shared.count("FileBreadcrumbMenu.separator")
        return palette.border.frame(height: 1).padding(.horizontal, 8).padding(.vertical, 4)
    }
}

private enum FileOpenInChoice: String {
    case defaultApp = "default-app"
    case finder

    static func name(of app: URL) -> String {
        let name = FileManager.default.displayName(atPath: app.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}

/// OpenInPicker.tsx in its compact form: the preferred app's icon, and a chevron that chooses the app.
/// tncode's choices are the file's default app and Finder.
private struct FileOpenInButton: View {
    let location: WorkspaceFilesLocation
    let path: String
    let isFolder: Bool
    let canAct: () -> Bool
    let failed: (String) -> Void
    @AppStorage("files-open-in") private var preference = FileOpenInChoice.defaultApp.rawValue
    @State private var apps: Apps?
    @State private var choosing = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private struct Apps {
        let path: String
        let defaultApp: URL?
        let defaultIcon: NSImage?
        let finderIcon: NSImage?
    }

    private var choices: [FileOpenInChoice] {
        apps?.defaultApp == nil ? [.finder] : [.defaultApp, .finder]
    }

    private var preferred: FileOpenInChoice {
        let choice = FileOpenInChoice(rawValue: preference) ?? .defaultApp
        return choices.contains(choice) ? choice : choices[0]
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("FileOpenInButton.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 0) {
            Button { open(preferred) } label: { icon(preferred, size: 14) }
                .buttonStyle(FileSplitSegmentStyle(width: nil))
                .help(Text(localized: "Open file in preferred editor"))
                .accessibilityLabel(Text(localized: "Open file in preferred editor"))
                .accessibilityIdentifier("files-open-in")
            palette.outlineBorder.frame(width: 1)
            Button { choosing.toggle() } label: { LucideIcon(.chevronDown, size: 16) }
                .buttonStyle(FileSplitSegmentStyle(width: 24))
                .help(Text(localized: "Choose editor"))
                .accessibilityLabel(Text(localized: "Choose editor"))
                .accessibilityIdentifier("files-choose-editor")
                .t3Popup(isPresented: $choosing, placement: T3PopupPlacement(align: .end)) { menu }
        }
        .frame(height: 24)
        .background(palette.outlineFill, in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.outlineBorder).allowsHitTesting(false) }
        .fixedSize()
        .onAppear(perform: loadApps)
        .onChange(of: path) { loadApps() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(localized: "Open in editor"))
    }

    private var menu: some View {
        let _ = DiagnosticActivity.shared.count("FileOpenInButton.menu")
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(choices, id: \.self) { choice in
                Button {
                    preference = choice.rawValue
                    choosing = false
                } label: {
                    HStack(spacing: 8) {
                        icon(choice, size: 16)
                        Text(verbatim: label(choice))
                        Spacer(minLength: 0)
                    }
                }
                .accessibilityAddTraits(choice == preferred ? .isSelected : [])
                .accessibilityIdentifier(choice == .defaultApp ? "files-open-default-app" : "files-show-in-finder")
            }
        }
        .buttonStyle(T3MenuRowStyle())
        .padding(4)
        .frame(minWidth: 180, alignment: .leading)
        .t3PopupSurface()
    }

    @ViewBuilder
    private func icon(_ choice: FileOpenInChoice, size: CGFloat) -> some View {
        let _ = DiagnosticActivity.shared.count("FileOpenInButton.icon")
        if let image = choice == .defaultApp ? apps?.defaultIcon : apps?.finderIcon {
            Image(nsImage: image).resizable().interpolation(.high).frame(width: size, height: size)
        } else {
            LucideIcon(.squareArrowOutUpRight, size: size)
        }
    }

    private func label(_ choice: FileOpenInChoice) -> String {
        switch choice {
        case .defaultApp: apps?.defaultApp.map(FileOpenInChoice.name(of:)) ?? ""
        case .finder: "Finder"
        }
    }

    private func loadApps() {
        guard apps?.path != path else { return }
        let workspace = NSWorkspace.shared
        let file = URL(fileURLWithPath: location.directory).appendingPathComponent(path)
        let defaultApp = isFolder ? nil : workspace.urlForApplication(toOpen: file)
        let finder = workspace.urlForApplication(withBundleIdentifier: "com.apple.finder")
        apps = Apps(path: path, defaultApp: defaultApp, defaultIcon: defaultApp.map { workspace.icon(forFile: $0.path) },
                    finderIcon: finder.map { workspace.icon(forFile: $0.path) })
    }

    private func open(_ choice: FileOpenInChoice) {
        guard canAct() else { return }
        do {
            let url = try WorkspaceFiles(directory: location.directory).itemURL(path)
            if choice == .finder && !isFolder {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } else if !NSWorkspace.shared.open(url) {
                throw WorkspaceError("The default app could not open this file.")
            }
        } catch {
            failed(error.localizedDescription)
        }
    }
}

/// One half of the outline split button (ui/group.tsx with outline xs buttons).
private struct FileSplitSegmentStyle: ButtonStyle {
    let width: CGFloat?

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("FileSplitSegmentStyle.makeBody")
        Chrome(configuration: configuration, width: width)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let width: CGFloat?
        @State private var hovering = false
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.t3Themes) private var t3Themes
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            let palette = T3Palette(colorScheme, t3Themes)
            configuration.label
                .foregroundStyle(hovering ? palette.foreground : palette.mutedForeground)
                .padding(.horizontal, width == nil ? 7 : 0)
                .frame(width: width, height: 24)
                .background(hovering || configuration.isPressed
                            ? (palette.isDark ? Color.white.opacity(0.07) : Color(hex: 0xF4F4F5, opacity: 0.5)) : .clear)
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.64)
                .onHover { hovering = $0 && isEnabled }
        }
    }
}

/// Outline "Try again" under a file error (FileSurfaceFailure).
private struct FileRetryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("FileRetryButtonStyle.makeBody")
        Chrome(configuration: configuration)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.t3Themes) private var t3Themes

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            let palette = T3Palette(colorScheme, t3Themes)
            configuration.label
                .t3Font(size: 12)
                .foregroundStyle(palette.foreground)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(hovering || configuration.isPressed ? palette.accentFill : .clear,
                            in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(palette.input) }
                .contentShape(RoundedRectangle(cornerRadius: 6))
                .onHover { hovering = $0 }
        }
    }
}

private struct WorkspaceFilePreviewView: View {
    @Environment(\.openWorkspaceContentLink) private var openWorkspaceContentLink
    let target: WorkspaceFileTarget
    let saves: WorkspaceFileSaves
    let pasteboard: NSPasteboard
    let refreshing: Int
    let lineReveal: WorkspaceFileLineReveal?
    let activeTarget: () -> WorkspaceFileTarget?
    /// Width left free on the right for the explorer, which the parent draws there.
    let explorerReserve: CGFloat
    @Binding var showingExplorer: Bool
    let breadcrumbs: FileBreadcrumbsView
    let openFile: (String) -> Void

    @State private var session: WorkspaceFileSaveSession?
    @State private var actionError: String?
    @State private var confirmDiscard = false
    @State private var wrapOverride: Bool?
    @State private var reload = 0
    @State private var dismissedReveal: UUID?
    @State private var copied = false
    @AppStorage("files-render-markdown") private var rendersMarkdown = false
    @AppStorage("files-render-table") private var rendersTable = true
    @AppStorage(DiffPreferences.wordWrap) private var defaultWordWrap = DiffPreferences.defaultWordWrap
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private struct ReadRequest: Equatable {
        let session: ObjectIdentifier?
        let refresh: Int
        let reload: Int
    }

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }
    private var draft: WorkspaceFileDraft? { session?.draft }
    private var wraps: Bool { wrapOverride ?? defaultWordWrap }

    private var pathComponents: [String] { target.path.components(separatedBy: "/") }

    private var renderFormat: WorkspaceFileRenderFormat? {
        guard session?.editorSource != nil else { return nil }
        return WorkspaceFileRenderFormat(path: target.path)
    }

    private func renderPreference(for format: WorkspaceFileRenderFormat) -> Binding<Bool> {
        format == .markdown ? $rendersMarkdown : $rendersTable
    }

    private var activeLineReveal: WorkspaceFileLineReveal? {
        lineReveal?.id == dismissedReveal ? nil : lineReveal
    }

    private func isRendering(_ format: WorkspaceFileRenderFormat) -> Bool {
        activeLineReveal == nil && renderPreference(for: format).wrappedValue
    }

    private var canWrap: Bool {
        if case .success(.largeText) = session?.preview { return true }
        if let renderFormat, isRendering(renderFormat) { return false }
        return session?.editorSource != nil
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilePreviewView.body")
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                FileSurfaceHeader { breadcrumbs } actions: { headerActions }
                notices
            }
            .background {
                GeometryReader { geometry in
                    Color.clear.preference(key: FileSurfaceChromeHeight.self, value: geometry.size.height)
                }
            }
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) { content }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                if explorerReserve > 0 {
                    Color.clear.frame(width: explorerReserve)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("files-preview")
        .onAppear {
            if session == nil { session = saves.acquire(target) }
        }
        .onDisappear {
            guard let session else { return }
            self.session = nil
            saves.release(session)
        }
        .onChange(of: refreshing) { _, _ in actionError = nil }
        .task(id: ReadRequest(session: session.map(ObjectIdentifier.init), refresh: refreshing, reload: reload)) {
            await session?.refresh()
        }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            copied = false
        }
        .alert("Discard unsaved edits?", isPresented: $confirmDiscard) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Edits", role: .destructive) {
                session?.discard()
                actionError = nil
                reload += 1
            }
            .accessibilityIdentifier("files-confirm-discard")
        } message: {
            Text("Reload \(pathComponents.last ?? target.path) from disk.")
        }
    }

    /// Open in, rendered/source, word wrap, copy and the explorer toggle (FilePreviewPanel.tsx).
    @ViewBuilder
    private var headerActions: some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilePreviewView.headerActions")
        FileOpenInButton(location: target.location, path: target.path, isFolder: false,
                         canAct: { activeTarget() == target }, failed: { actionError = $0 })
        if let renderFormat {
            let rendered = isRendering(renderFormat)
            let label = renderFormat.toggleLabel(rendered: rendered)
            Button {
                dismissedReveal = lineReveal?.id
                renderPreference(for: renderFormat).wrappedValue = !rendered
            } label: {
                LucideIcon(rendered ? .codeXml : renderFormat == .markdown ? .eye : .table2, size: 14)
            }
            .buttonStyle(T3IconButtonStyle(size: 28, active: rendered))
            .help(Text(localized: label))
            .accessibilityLabel(Text(localized: label))
            .accessibilityIdentifier("files-toggle-rendered")
        }
        if canWrap {
            let label = wraps ? "Disable word wrap" : "Enable word wrap"
            Button { wrapOverride = !wraps } label: {
                LucideIcon(.textWrap, size: 14)
            }
            .buttonStyle(T3IconButtonStyle(size: 28, active: wraps))
            .help(Text(localized: label))
            .accessibilityLabel(Text(localized: label))
            .accessibilityIdentifier("files-word-wrap")
        }
        if let text = draft?.text ?? session?.diskText?.text {
            let label = copied ? "Copied" : "Copy contents"
            Button {
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
                copied = true
            } label: {
                LucideIcon(copied ? .check : .copy, size: 14)
            }
            .buttonStyle(T3IconButtonStyle(size: 28))
            .help(Text(localized: label))
            .accessibilityLabel(Text(localized: label))
            .accessibilityIdentifier("files-copy-contents")
        }
        let explorerLabel = showingExplorer ? "Hide file explorer" : "Show file explorer"
        Button { showingExplorer.toggle() } label: {
            LucideIcon(.folderTree, size: 14)
        }
        .buttonStyle(T3IconButtonStyle(size: 28, active: showingExplorer))
        .help(Text(localized: explorerLabel))
        .accessibilityLabel(Text(localized: explorerLabel))
        .accessibilityIdentifier("files-toggle-explorer")
    }

    @ViewBuilder
    private var notices: some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilePreviewView.notices")
        if session?.isReadOnly == true {
            FileSurfaceNotice(message: String(localized: "Read-only connection. Unsaved edits are kept until write access returns."),
                              tone: .muted, id: "files-read-only") { discardButton }
        } else if let message = actionError ?? session?.saveError?.localizedDescription ??
                    (session?.changedOnDisk == true ? WorkspaceFileError.changed.localizedDescription : nil) {
            FileSurfaceNotice(message: message, tone: .warning, id: "files-save-error") { discardButton }
        }
    }

    /// Unsaved edits that cannot be written stay until they are saved or discarded here.
    @ViewBuilder
    private var discardButton: some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilePreviewView.discardButton")
        if draft != nil {
            Button { confirmDiscard = true } label: {
                Text("Discard Edits…").t3Font(size: 11, weight: .medium)
            }
            .buttonStyle(T3TextLinkStyle(color: palette.foreground, underline: true))
            .accessibilityIdentifier("files-discard")
        }
    }

    @ViewBuilder
    private var content: some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilePreviewView.content")
        if let session, let source = session.editorSource {
            let text = draft?.text ?? source.text
            if let renderFormat, isRendering(renderFormat) {
                WorkspaceRenderedFileView(format: renderFormat, text: text, openLink: openMarkdownLink)
            } else {
                FileTextView(text: text, editable: session.isEditable, wraps: wraps,
                             identifier: "files-editor", lineReveal: activeLineReveal, saveSession: session) { text in
                    guard self.session === session else { return }
                    session.edit(text, from: source)
                }
            }
        } else {
            switch session?.preview {
            case .none:
                FileSpinningGlyph(glyph: .loaderCircle, size: 20, spinning: true)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(localized: "Loading file"))
            case .failure(let error):
                VStack(spacing: 12) {
                    Text(verbatim: error.localizedDescription)
                        .t3Font(size: 12)
                        .lineSpacing(3)
                        .foregroundStyle(palette.destructive)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("files-preview-error")
                    Button { reload += 1 } label: { Text("Try again") }
                        .buttonStyle(FileRetryButtonStyle())
                        .accessibilityIdentifier("files-preview-retry")
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .success(.text):
                EmptyView()
            case .success(.largeText(let file)):
                WorkspaceLargeTextView(file: file, wraps: wraps, retry: { reload += 1 })
            case .success(.binary(let prefix, let size)):
                status(String(localized: "Binary file (\(formattedSize(size))). Showing \(prefix.count) bytes."),
                       id: "files-binary-preview")
                FileTextView(text: hexadecimal(prefix), editable: false, wraps: false, identifier: "files-contents")
            case .success(.sqlite(let file)):
                WorkspaceSQLiteView(file: file, retry: { reload += 1 })
                    .id(file.id)
            case .success(.archive(let file)):
                WorkspaceArchiveView(file: file, retry: { reload += 1 })
                    .id(file.id)
            case .success(.image(let file)):
                WorkspaceImageView(file: file, name: pathComponents.last ?? target.path)
                    .id(file.id)
            case .success(.pdf(let file)):
                WorkspacePDFView(file: file, name: pathComponents.last ?? target.path,
                                 position: { saves.pdfPosition(for: target) },
                                 remember: { saves.rememberPDFPosition($0, for: target) },
                                 retry: { reload += 1 }, save: { savePDF(file) })
            }
        }
    }

    private func openMarkdownLink(_ url: URL) {
        guard activeTarget() == target else { return }
        switch url.scheme?.lowercased() {
        case "http", "https", "mailto":
            openWorkspaceContentLink(url)
        case nil:
            guard url.host == nil, !url.path.isEmpty else { return }
            let root = URL(fileURLWithPath: target.location.directory, isDirectory: true).standardizedFileURL
            let base = root.appendingPathComponent(target.path).deletingLastPathComponent()
            let destination = URL(fileURLWithPath: url.path, relativeTo: base).standardizedFileURL
            let prefix = root.path == "/" ? "/" : root.path + "/"
            guard destination.path.hasPrefix(prefix) else { return }
            let relative = String(destination.path.dropFirst(prefix.count))
            if (try? WorkspaceFiles(directory: target.location.directory).fileURL(relative)) != nil {
                openFile(relative)
            }
        default:
            break
        }
    }

    private func savePDF(_ file: WorkspacePDFFile) {
        guard activeTarget() == target else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = pathComponents.last ?? target.path
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try file.data.write(to: url, options: .atomic)
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func status(_ message: String, id: String) -> some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceFilePreviewView.status")
        return Text(verbatim: message)
            .t3Font(size: 12)
            .foregroundStyle(palette.mutedForeground)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .accessibilityIdentifier(id)
    }

    private func formattedSize(_ size: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    private func hexadecimal(_ bytes: Data) -> String {
        stride(from: 0, to: bytes.count, by: 16).map { offset in
            let row = bytes.dropFirst(offset).prefix(16)
            return String(format: "%08X  ", offset) +
                row.map { String(format: "%02X", $0) }.joined(separator: " ")
        }.joined(separator: "\n")
    }
}

private struct WorkspaceLargeTextView: View {
    let file: WorkspaceLargeTextFile
    let wraps: Bool
    let retry: () -> Void

    private struct Request: Equatable {
        let id = UUID()
        let line: Int64
        let select: Bool
    }

    private struct Load: Equatable {
        let fileID: UUID
        let request: Request
    }

    private struct Display {
        let id = UUID()
        let load: Load
        let page: WorkspaceLargeTextPage
    }

    @State private var request = Request(line: 1, select: false)
    @State private var completed: Load?
    @State private var display: Display?
    @State private var lineInput = ""
    @State private var lineError: String?
    @State private var readError: String?

    var body: some View {
        let _ = DiagnosticActivity.shared.count("WorkspaceLargeTextView.body")
        let load = Load(fileID: file.id, request: request)
        let visible = display.flatMap { $0.load.fileID == file.id ? $0 : nil }
        let reading = load != completed
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Large file (\(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)))")
                    .accessibilityIdentifier("files-large-preview")
                HStack(spacing: 6) {
                    fileButton("Previous Page", "chevron.left", id: "files-large-previous") {
                        if let page = visible?.page {
                            request = Request(line: page.firstLine - Int64(WorkspaceLargeTextPage.lineCount), select: false)
                        }
                    }
                    .disabled(reading || (visible?.page.firstLine ?? 1) == 1)
                    fileButton("Next Page", "chevron.right", id: "files-large-next") {
                        if let page = visible?.page { request = Request(line: page.lastLine + 1, select: false) }
                    }
                    .disabled(reading || visible?.page.hasNext != true)
                    TextField("Go to Line", text: $lineInput)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("files-large-line")
                        .onSubmit(goToLine)
                    Button("Go", action: goToLine)
                        .accessibilityIdentifier("files-large-go")
                }
                if let page = visible?.page {
                    Text("Lines \(page.firstLine.formatted())–\(page.lastLine.formatted())")
                        .accessibilityIdentifier("files-large-range")
                    if page.hasClippedLines { Text("Long lines show their first 16 KiB.") }
                }
                if let lineError {
                    Text(lineError).accessibilityIdentifier("files-large-line-error")
                }
                if reading {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading lines")
                } else if let readError {
                    Text("Could not read file. \(readError)")
                        .accessibilityIdentifier("files-large-error")
                    Button("Retry", action: retry)
                        .accessibilityIdentifier("files-preview-retry")
                }
            }
            .t3Font(.caption)
            .foregroundStyle(.secondary)
            .padding(8)
            if let visible {
                FileTextView(text: visible.page.lines.joined(separator: "\n"), editable: false, wraps: wraps,
                             identifier: "files-contents", reveal: (visible.id, selection(in: visible)))
            }
        }
        .task(id: load) { await read(load, after: visible?.page) }
    }

    private func goToLine() {
        guard let line = Int64(lineInput.trimmingCharacters(in: .whitespaces)), line > 0 else {
            lineError = String(localized: "Enter a positive line number.")
            return
        }
        request = Request(line: line, select: true)
    }

    private func read(_ load: Load, after previous: WorkspaceLargeTextPage?) async {
        lineError = nil
        readError = nil
        let file = file
        do {
            let page = try await loadWorkspaceFiles { try file.page(containing: load.request.line, after: previous) }
            try Task.checkCancellation()
            display = Display(load: load, page: page)
        } catch WorkspaceLargeTextError.lineNotFound {
            guard !Task.isCancelled else { return }
            lineError = WorkspaceLargeTextError.lineNotFound.localizedDescription
        } catch {
            guard !Task.isCancelled else { return }
            display = nil
            readError = error.localizedDescription
        }
        completed = load
    }

    private func selection(in display: Display) -> NSRange {
        guard display.load.request.select else { return NSRange(location: 0, length: 0) }
        let page = display.page
        let index = Int(display.load.request.line - page.firstLine)
        let start = page.lines.prefix(index).reduce(0) { $0 + $1.utf16.count + 1 }
        return NSRange(location: start, length: page.lines[index].utf16.count)
    }
}

func fileButton(_ label: String, _ symbol: String, id: String,
                action: @escaping () -> Void) -> some View {
    let _ = DiagnosticActivity.shared.count("fileButton")
    return Button(action: action) { Image(systemName: symbol).frame(width: 18, height: 18) }
        .buttonStyle(.plain)
        .help(Text(localized: label))
        .accessibilityLabel(Text(localized: label))
        .accessibilityIdentifier(id)
}

struct FileTextView: NSViewRepresentable {
    let text: String
    let editable: Bool
    let wraps: Bool
    let identifier: String
    var reveal: (id: UUID, range: NSRange)?
    var lineReveal: WorkspaceFileLineReveal?
    var saveSession: WorkspaceFileSaveSession?
    var edit: ((String) -> Void)?

    func makeNSView(context: Context) -> NSScrollView {
        DiagnosticActivity.shared.count("FileTextView.makeNSView")
        let scroll = NSTextView.scrollableTextView()
        guard let textView = scroll.documentView as? NSTextView else { return scroll }
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.allowsUndo = true
        textView.font = context.environment.t3Typography.codeNSFont
        textView.textContainerInset = NSSize(width: 5, height: 8)
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.setAccessibilityLabel(String(localized: "File Contents"))
        textView.setAccessibilityIdentifier(identifier)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        DiagnosticActivity.shared.count("FileTextView.updateNSView")
        guard let textView = scroll.documentView as? NSTextView else { return }
        context.coordinator.saveSession = saveSession
        context.coordinator.edit = nil
        textView.isEditable = editable
        textView.setAccessibilityIdentifier(identifier)
        let font = context.environment.t3Typography.codeNSFont
        if textView.font != font { textView.font = font }
        if !textView.string.utf8.elementsEqual(text.utf8) {
            textView.string = text
            textView.undoManager?.removeAllActions(withTarget: textView)
        }
        context.coordinator.edit = edit
        if let container = textView.textContainer, container.widthTracksTextView != wraps {
            scroll.hasHorizontalScroller = !wraps
            textView.isHorizontallyResizable = !wraps
            textView.autoresizingMask = wraps ? [.width] : []
            container.containerSize = NSSize(width: wraps ? max(1, scroll.contentSize.width) : .greatestFiniteMagnitude,
                                             height: .greatestFiniteMagnitude)
            container.widthTracksTextView = wraps
            if wraps { textView.setFrameSize(NSSize(width: scroll.contentSize.width, height: textView.frame.height)) }
        }
        if let reveal, context.coordinator.revealed != reveal.id {
            context.coordinator.revealed = reveal.id
            textView.setSelectedRange(reveal.range)
            textView.scrollRangeToVisible(NSRange(location: reveal.range.location, length: 0))
        }
        if let lineReveal, context.coordinator.revealed != lineReveal.id {
            let coordinator = context.coordinator
            coordinator.revealed = lineReveal.id
            if let range = lineReveal.range(in: textView.string as NSString) {
                textView.setSelectedRange(range)
                // A newly opened Files panel gets its size after the representable update.
                Task { @MainActor [weak scroll, weak textView, weak coordinator] in
                    guard let scroll, let textView, coordinator?.revealed == lineReveal.id,
                          textView.selectedRange() == range else { return }
                    scroll.layoutSubtreeIfNeeded()
                    textView.scrollRangeToVisible(NSRange(location: range.location, length: 0))
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        DiagnosticActivity.shared.count("FileTextView.dismantleNSView")
        coordinator.edit = nil
        coordinator.saveSession = nil
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        weak var saveSession: WorkspaceFileSaveSession?
        var edit: ((String) -> Void)?
        var revealed: UUID?

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            edit?(textView.string)
        }
    }
}

import SwiftUI

struct PullRequestCodeView: View {
    private struct AnnotationRead: Equatable {
        let snapshot: GitHubPullRequestCodeRevision?
        let revision: Int
    }
    private struct Navigation: Equatable {
        let identity: PullRequestCodeSession.Identity
        let commit: String?
        let reveal: PullRequestCodeReveal?
    }

    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let refresh: () -> Void
    let reviewDraft: PullRequestReviewDraft?
    let reveal: PullRequestCodeReveal?
    let selectedCommit: String?
    @State private var session: PullRequestCodeSession
    @StateObject private var standaloneDraft = PullRequestReviewDraft()
    @AppStorage("pull-request.diff.split") private var split = false
    @AppStorage("pull-request.diff.wrap") private var wrap = true
    @AppStorage("pull-request.diff.hide-whitespace") private var hideWhitespace = false
    @AppStorage("pull-request.diff.hide-tests") private var hideTests = false
    @AppStorage("pull-request.diff.file-tree") private var showTree = false
    @AppStorage("pull-request.diff.tree-width") private var preferredTreeWidth = 0.0
    @State private var dragWidth: CGFloat?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    private var palette: T3Palette { T3Palette(colorScheme, themes) }

    init(reader: GitHubReader, details: GitHubPullRequestDetails, refresh: @escaping () -> Void,
         reviewDraft: PullRequestReviewDraft? = nil, reveal: PullRequestCodeReveal? = nil,
         selectedCommit: String? = nil, codeSession: PullRequestCodeSession? = nil) {
        self.reader = reader
        self.details = details
        self.refresh = refresh
        self.reviewDraft = reviewDraft
        self.reveal = reveal
        self.selectedCommit = selectedCommit
        _session = State(initialValue: codeSession ?? PullRequestCodeSession())
    }

    private var identity: PullRequestCodeSession.Identity { .init(reader: reader, details: details) }
    private var visibleFiles: [GitHubPullRequestFile] {
        guard hideTests else { return session.files }
        return session.files.filter { file in
            !PullRequestFileTree.isTest(file.path) || session.selection?.path == file.path
        }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCodeView.body")
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                toolbar(wide: geometry.size.width >= 512)
                Divider()
                if session.identity != identity {
                    pageStatus.padding(12)
                } else if let error = session.pageError, error is GitHubPullRequestFilesError {
                    stale(error)
                } else if session.files.isEmpty {
                    emptyCatalog
                } else {
                    let treeWidth = showTree ? min(max(100, geometry.size.width - 100),
                                                   max(192, preferredTreeWidth > 0 ? preferredTreeWidth : min(320, geometry.size.width * 0.4))) : 0
                    HStack(alignment: .top, spacing: 0) {
                        diffList(width: max(1, geometry.size.width - treeWidth - (showTree ? 1 : 0)))
                        if showTree {
                            Divider().overlay {
                                Color.clear.frame(width: 7).contentShape(Rectangle())
                                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                        .onChanged { drag in
                                            let start = dragWidth ?? treeWidth
                                            dragWidth = start
                                            preferredTreeWidth = min(geometry.size.width - 100, max(192, start - drag.translation.width))
                                        }
                                        .onEnded { _ in dragWidth = nil })
                            }.zIndex(1)
                            fileList.frame(width: treeWidth)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .task(id: Navigation(identity: identity, commit: selectedCommit, reveal: reveal)) {
            await session.activate(reader: reader, details: details, selectedCommit: selectedCommit, reveal: reveal)
        }
        .task(id: session.snapshot) { await session.loadCommits(reader: reader) }
        .task(id: session.snapshot) { await session.loadViewed(reader: reader) }
        .task(id: AnnotationRead(snapshot: session.snapshot, revision: session.annotationRevision)) {
            await session.loadThreads(reader: reader)
        }
    }

    private func toolbar(wide: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCodeView.toolbar")
        return HStack(spacing: 4) {
            Menu {
                Button("All commits") { changeScope(nil) }
                ForEach(session.commits) { entry in
                    Button { changeScope(entry.id) } label: {
                        Text(verbatim: "\(entry.title)   \(entry.id.prefix(7))")
                    }
                }
                if session.commitError != nil {
                    Button("Retry loading commits") { Task { await session.loadCommits(reader: reader) } }
                }
            } label: {
                HStack(spacing: 5) {
                    if let oid = session.commitOID {
                        Text(verbatim: wide ? session.commit?.title ?? String(oid.prefix(7)) : String(oid.prefix(7)))
                    } else { Text("All commits") }
                    Image(systemName: "chevron.down").imageScale(.small)
                }
                .lineLimit(1)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .fixedSize(horizontal: session.commitOID == nil, vertical: true)
            .frame(maxWidth: session.commitOID == nil ? nil : 220, alignment: .leading)
            .accessibilityLabel("Diff scope")
            .accessibilityIdentifier("pr-code-commit-picker")
            if session.identity == identity, session.total != nil || !session.files.isEmpty {
                Group {
                    if let total = session.total, total != session.files.count {
                        Text("\(session.files.count) of \(total) files")
                    } else if session.files.count == 1 { Text("1 file") }
                    else { Text("\(session.files.count) files") }
                }
                .foregroundStyle(palette.mutedForeground)
                .padding(.leading, 5)
                .accessibilityIdentifier("pr-files-count")
            }
            if wide, let viewed = session.viewed {
                let count = session.files.count(where: { viewed.files[$0.path] == .viewed })
                Text("\(count) of \(session.files.count) viewed").foregroundStyle(palette.mutedForeground)
            }
            Spacer(minLength: 0)
            if wide {
                tool("Hide whitespace changes", icon: "paragraphsign", active: hideWhitespace) { hideWhitespace.toggle() }
                HStack(spacing: 0) {
                    tool("Unified diff", icon: "rectangle.split.1x2", active: !split) { split = false }
                    tool("Split diff", icon: "rectangle.split.2x1", active: split) { split = true }
                }
                .background(palette.muted, in: RoundedRectangle(cornerRadius: 7))
                tool("Wrap lines", icon: "text.line.first.and.arrowtriangle.forward", active: wrap) { wrap.toggle() }
            }
            Menu {
                Picker("Diff layout", selection: $split) {
                    Text("Unified diff").tag(false)
                    Text("Split diff").tag(true)
                }
                Toggle("Wrap lines", isOn: $wrap)
                Toggle("Hide whitespace changes", isOn: $hideWhitespace)
                Toggle("Hide test files", isOn: $hideTests)
                Divider()
                if session.viewedError != nil {
                    Button("Retry viewed status") { Task { await session.loadViewed(reader: reader) } }
                }
                if session.viewed?.partial == true { Text("GitHub returned a partial viewed status list.") }
                Button("Refresh review annotations") { Task { await session.loadThreads(reader: reader, refresh: true) } }
                Link("Open files on GitHub", destination: commitLink)
                    .accessibilityIdentifier("pr-files-open")
            } label: { Image(systemName: "slider.horizontal.3").frame(width: 24, height: 28) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Diff options")
            let allFolded = visibleFiles.allSatisfy { session.isFolded($0.path) }
            Button { session.foldAll(!allFolded) } label: {
                LucideIcon(allFolded ? .chevronsUpDown : .chevronsDownUp, size: 14)
            }
            .buttonStyle(T3IconButtonStyle(size: 24))
            .accessibilityLabel(allFolded ? Text("Expand file diff") : Text("Collapse file diff"))
            .help(allFolded ? Text("Expand file diff") : Text("Collapse file diff"))
            tool("Changed files", icon: "list.bullet.indent", active: showTree) { showTree.toggle() }
                .accessibilityIdentifier("pr-code-file-tree")
        }
        .t3Font(size: 12)
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 39)
    }

    private func tool(_ label: LocalizedStringKey, icon: String, active: Bool = false,
                      action: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCodeView.tool")
        return Button(action: action) { Image(systemName: icon) }
            .buttonStyle(T3IconButtonStyle(active: active))
            .help(Text(label)).accessibilityLabel(Text(label))
    }

    private func changeScope(_ oid: String?) {
        session.selectCommit(oid)
        Task { await session.loadSelection(reader: reader, details: details) }
    }

    private var commitLink: URL {
        if let oid = session.commitOID { return details.url.appendingPathComponent("commits").appendingPathComponent(oid) }
        return details.url.appendingPathComponent("files")
    }

    private func diffList(width: CGFloat) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCodeView.diffList")
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(visibleFiles, id: \.path) { file in
                        fileSection(file, width: width, proxy: proxy).id(file.path)
                    }
                    if visibleFiles.isEmpty { Text("No files match the filter.").padding(8) }
                    footer
                }
                .scrollTargetLayout()
                .reportPullRequestScrollOffset()
            }
            .scrollPosition(id: $session.scrollPath, anchor: .top)
            .onChange(of: session.selection) { _, selection in
                if let selection { proxy.scrollTo(selection.path, anchor: .top) }
            }
        }
        .frame(width: width)
        .clipped()
    }

    private func fileSection(_ file: GitHubPullRequestFile, width: CGFloat, proxy: ScrollViewProxy) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCodeView.fileSection")
        let folded = session.isFolded(file.path)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    if folded { session.select(path: file.path) }
                    else { session.setFolded(true, path: file.path) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: folded ? "chevron.right" : "chevron.down")
                            .imageScale(.small).foregroundStyle(palette.mutedForeground)
                        Image(systemName: statusIcon(file.status)).foregroundStyle(palette.info)
                        Text(verbatim: file.path).lineLimit(1).truncationMode(.middle)
                            .accessibilityIdentifier("pr-file-diff-path")
                        Spacer(minLength: 0)
                        Text(verbatim: "+\(file.additions)").foregroundStyle(palette.success)
                        Text(verbatim: "−\(file.deletions)").foregroundStyle(palette.destructiveForeground)
                    }
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: file.path))
                .accessibilityIdentifier("pr-file-section-\(file.path)")
                if let state = session.viewed?.files[file.path] {
                    Toggle(isOn: Binding(get: { state == .viewed }, set: { value in
                        Task { await session.mark(file, viewed: value, reader: reader) }
                    })) { if width > 400 { Text("Viewed") } }
                    .toggleStyle(.checkbox)
                    .disabled(session.markingPath != nil)
                    .accessibilityLabel("Viewed")
                    .accessibilityIdentifier("pr-file-viewed")
                    if state == .dismissed {
                        Image(systemName: "arrow.clockwise").help("This file changed since you marked it viewed.")
                    }
                }
            }
            .t3Font(size: 12)
            .padding(.horizontal, 12)
            if !folded, let snapshot = session.snapshot {
                if let previousPath = file.previousPath {
                    Text("Previously \(previousPath)").t3Font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 12).accessibilityIdentifier("pr-file-diff-previous-path")
                }
                if let error = session.retryErrors[file.path] {
                    Text(error.localizedDescription).t3Font(.caption).accessibilityIdentifier("pr-file-diff-error")
                }
                if session.retrying.contains(file.path) { ProgressView().controlSize(.small) }
                let document = session.document(for: file)
                let selection = session.selection.flatMap { $0.path == file.path ? $0 : nil }
                let commit = session.commit
                PullRequestFileDiffView(
                    file: file, patch: document.patch, diff: document.diff, reference: details.reference, head: details.headOID,
                    commit: session.commitOID, markdownRevision: details.markdownRevision, markdownReader: reader,
                    draft: reviewDraft ?? standaloneDraft, canStageNotes: reviewDraft != nil,
                    threads: session.commitOID == nil ? reviewThreads(for: file) : [], split: split, wrap: wrap,
                    hideWhitespace: hideWhitespace, reveal: selection?.target, revealID: selection?.id,
                    viewportWidth: width, proxy: proxy,
                    retry: { Task { await session.retryPatch(file, reader: reader) } },
                    loadContext: { diff in try await reader.pullRequestCodeContext(for: file, diff: diff, in: snapshot, commit: commit) },
                    revisionChanged: { session.pageError = $0 }
                )
                .id(ObjectIdentifier(document))
            }
        }
        .frame(width: width, alignment: .leading)
    }

    private func reviewThreads(for file: GitHubPullRequestFile) -> [GitHubPullRequestCodeThread] {
        let threads = session.threads ?? [:]
        let direct = threads[file.path, default: []]
        guard let previous = file.previousPath, previous != file.path else { return direct }
        return direct + threads[previous, default: []]
    }

    private func statusIcon(_ status: String) -> String {
        switch status {
        case "added": "plus.square"
        case "removed": "minus.square"
        case "renamed": "arrow.right.square"
        default: "smallcircle.filled.circle"
        }
    }

    private var fileList: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCodeView.fileList")
        let files = visibleFiles.filter { file in
            session.filter.isEmpty || file.path.localizedCaseInsensitiveContains(session.filter)
                || file.previousPath?.localizedCaseInsensitiveContains(session.filter) == true
        }
        let rows = PullRequestFileTree.rows(for: files.map(\.path), collapsed: session.filter.isEmpty ? session.collapsedFolders : [])
        let indexes = Dictionary(uniqueKeysWithValues: session.files.enumerated().map { ($1.path, $0) })
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Files").t3Font(size: 12, weight: .medium)
                Spacer()
                Text(verbatim: String(files.count)).foregroundStyle(.secondary)
                Menu {
                    Button("Expand all folders") { session.collapsedFolders.removeAll() }
                    Button("Collapse all folders") { session.collapsedFolders = Set(PullRequestFileTree.folders(for: files.map(\.path))) }
                } label: { Label("File tree options", systemImage: "ellipsis").labelStyle(.iconOnly) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }.padding(.horizontal, 12).frame(height: 38)
            Divider()
            TextField("Filter files", text: $session.filter)
                .textFieldStyle(.roundedBorder).padding(6).accessibilityIdentifier("pr-file-filter")
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if rows.isEmpty { Text("No files match the filter.").foregroundStyle(.secondary) }
                        ForEach(rows) { row in
                            switch row.kind {
                            case .folder(let expanded):
                                Button {
                                    if expanded { session.collapsedFolders.insert(row.path) }
                                    else { session.collapsedFolders.remove(row.path) }
                                } label: {
                                    HStack {
                                        Image(systemName: expanded ? "chevron.down" : "chevron.right").foregroundStyle(.secondary)
                                        Text(verbatim: row.name).lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 23, alignment: .leading)
                                    .padding(.leading, 12 + CGFloat(row.depth) * 12).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain).disabled(!session.filter.isEmpty)
                            case .file:
                                if let index = indexes[row.path] {
                                    let file = session.files[index]
                                    Button { session.select(path: file.path) } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: session.viewed?.files[row.path] == .viewed ? "checkmark.circle.fill" : "doc")
                                            Text(verbatim: row.name).lineLimit(1).truncationMode(.middle)
                                            Spacer(minLength: 1)
                                            Text(verbatim: String(file.status.prefix(1)).uppercased())
                                        }
                                        .frame(minHeight: 23).padding(.leading, 16 + CGFloat(row.depth) * 12)
                                        .padding(.trailing, 10).contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain).foregroundStyle(palette.link)
                                    .background(session.selection?.path == file.path ? palette.rowSelected : .clear)
                                    .help(file.path).accessibilityLabel(Text(verbatim: file.path))
                                    .accessibilityIdentifier("pr-file-row-\(index)").id(row.path)
                                }
                            }
                        }
                    }
                }
                .accessibilityLabel("Pull request #\(details.reference.number) files")
                .accessibilityIdentifier("pr-files-list")
                .onChange(of: session.selection, initial: true) {
                    if let selection = session.selection { proxy.scrollTo(selection.path, anchor: .center) }
                }
            }
            if let next = session.nextPage {
                Button("Load more files") { requestPage(next) }.disabled(session.loadingPage).padding(6)
                    .accessibilityIdentifier("pr-files-tree-load-more")
            }
        }.t3Font(size: 12)
    }

    @ViewBuilder private var footer: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCodeView.footer")
        if session.revealMissing { Text("The linked file is outside the available changes.").padding(8) }
        if let error = session.threadsError {
            Button("Retry review annotations") { Task { await session.loadThreads(reader: reader, refresh: true) } }
                .help(error.localizedDescription)
        }
        if session.loadingPage || session.pageError != nil {
            pageStatus.padding(8)
        } else if let next = session.nextPage {
            Button("Load more files") { requestPage(next) }
                .accessibilityIdentifier("pr-files-load-more").padding(8)
                .task(id: next) { await session.loadPage(next, reader: reader, details: details) }
        } else if let total = session.total, session.files.count < total {
            Text("GitHub returned a partial file list.").padding(8).accessibilityIdentifier("pr-files-partial")
        }
    }

    private func requestPage(_ number: Int) {
        Task {
            await session.loadPage(number, reader: reader, details: details)
            if session.pageError == nil { await session.loadSelection(reader: reader, details: details) }
        }
    }

    @ViewBuilder private var emptyCatalog: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCodeView.emptyCatalog")
        if session.pageError != nil || session.loadingPage || session.snapshot == nil {
            pageStatus.padding(12)
        } else if session.total == 0 || session.commitOID != nil {
            Text(session.commitOID == nil ? "This pull request has no file changes." : "This commit has no file changes.")
                .padding(12).accessibilityIdentifier("pr-files-empty")
        } else { Text("GitHub returned a partial file list.").padding(12).accessibilityIdentifier("pr-files-partial") }
    }

    @ViewBuilder private var pageStatus: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCodeView.pageStatus")
        if let error = session.pageError {
            VStack(alignment: .leading, spacing: 6) {
                Text(error.localizedDescription).accessibilityIdentifier("pr-files-error")
                Button("Retry") { requestPage(session.nextPage ?? 1) }.accessibilityIdentifier("pr-files-retry")
            }
        } else {
            ProgressView(session.files.isEmpty ? "Loading changed files…" : "Loading more files…")
                .controlSize(.small).accessibilityIdentifier("pr-files-loading")
        }
    }

    private func stale(_ error: Error) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCodeView.stale")
        return VStack(alignment: .leading, spacing: 6) {
            Text(error.localizedDescription).accessibilityIdentifier("pr-files-stale")
            Button("Load latest changes", action: refresh).accessibilityIdentifier("pr-files-refresh")
        }.padding(12)
    }
}

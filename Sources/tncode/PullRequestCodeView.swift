import SwiftUI

struct PullRequestCodeView: View {
    private struct Scope: Equatable {
        let reference: GitHubPullRequestReference
        let head: String
        let commit: String?
    }

    private struct PageRequest: Equatable {
        let scope: Scope
        let page: Int
        let id = UUID()
    }

    private struct FileRequest: Equatable {
        let scope: Scope
        let path: String
        let retryPatch: Bool
        let id = UUID()
    }

    private struct OpenFile {
        let path: String
        let patch: GitHubPullRequestFile.Patch
        let diff: PullRequestDiff?
        let retryError: Error?

        init(path: String, patch: GitHubPullRequestFile.Patch, retryError: Error? = nil) {
            self.path = path
            self.patch = patch
            self.retryError = retryError
            if case .text(let text, _) = patch { diff = PullRequestDiff(text) }
            else { diff = nil }
        }
    }

    private enum FilePhase {
        case loading
        case ready(OpenFile)
        case failed(Error)
    }

    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let refresh: () -> Void
    let reviewDraft: PullRequestReviewDraft?
    let reveal: PullRequestCodeReveal?
    let selectedCommit: String?

    @AppStorage("pull-request.diff.split") private var split = false
    @AppStorage("pull-request.diff.wrap") private var wrap = false
    @AppStorage("pull-request.diff.hide-whitespace") private var hideWhitespace = false
    @AppStorage("pull-request.diff.hide-tests") private var hideTests = false
    @StateObject private var standaloneDraft = PullRequestReviewDraft()
    @State private var commitOID: String?
    @State private var commits: [GitHubPullRequestCodeCommit] = []
    @State private var commitError: Error?
    @State private var commitAttempt = 0
    @State private var snapshot: GitHubPullRequestCodeRevision?
    @State private var catalogScope: Scope?
    @State private var files: [GitHubPullRequestFile] = []
    @State private var nextPage: Int?
    @State private var total: Int?
    @State private var pageRequest: PageRequest?
    @State private var pageError: Error?
    @State private var loadingPage = true
    @State private var fileRequest: FileRequest?
    @State private var browsingFiles = false
    @State private var filePhase: FilePhase = .loading
    @State private var pendingReveal: PullRequestCodeReveal.Target?
    @State private var revealedPath: String?
    @State private var lineReveal: PullRequestCodeReveal.Target?
    @State private var revealMissing = false
    @State private var filter = ""
    @State private var collapsedFolders: Set<String> = []
    @State private var foldedFile: String?
    @State private var viewed: GitHubPullRequestViewedFiles?
    @State private var viewedError: Error?
    @State private var viewedAttempt = 0
    @State private var markingPath: String?
    @State private var threads: [String: [GitHubPullRequestCodeThread]] = [:]
    @State private var threadsError: Error?
    @State private var threadsAttempt = 0

    init(reader: GitHubReader, details: GitHubPullRequestDetails, refresh: @escaping () -> Void,
         reviewDraft: PullRequestReviewDraft? = nil, reveal: PullRequestCodeReveal? = nil,
         selectedCommit: String? = nil) {
        self.reader = reader
        self.details = details
        self.refresh = refresh
        self.reviewDraft = reviewDraft
        self.reveal = reveal
        self.selectedCommit = selectedCommit
        let target = reveal?.target(in: details.reference)
        _commitOID = State(initialValue: target?.choosesScope == true ? target?.commit : selectedCommit)
        _pendingReveal = State(initialValue: target)
    }

    private var scope: Scope { Scope(reference: details.reference, head: details.headOID, commit: commitOID) }

    private var commit: GitHubPullRequestCodeCommit? { commits.first { $0.id == commitOID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            toolbar
            Divider()
            if catalogScope != scope || (files.isEmpty && loadingPage) {
                pageStatus.padding(12)
            } else if let pageError, pageError is GitHubPullRequestFilesError {
                stale(pageError)
            } else if files.isEmpty {
                emptyCatalog
            } else {
                GeometryReader { geometry in
                    if geometry.size.width >= 580 {
                        HStack(spacing: 0) {
                            diff
                            Divider()
                            fileList.frame(width: 198)
                        }
                    } else if fileRequest == nil || browsingFiles {
                        fileList
                    } else {
                        VStack(alignment: .leading, spacing: 0) {
                            Button { browsingFiles = true } label: {
                                Label("Changed files", systemImage: "chevron.left")
                            }
                            .buttonStyle(T3SmallButtonStyle(kind: .ghost))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            diff
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: scope) { await loadScope(scope) }
        .task(id: pageRequest) {
            if let pageRequest { await loadPage(pageRequest) }
        }
        .task(id: fileRequest) {
            if let fileRequest { await loadFile(fileRequest) }
        }
        .task(id: commitAttempt) {
            if commitOID == nil { await loadCommits() }
        }
        .task(id: viewedAttempt) { await loadViewed() }
        .task(id: threadsAttempt) { await loadThreads() }
        .onChange(of: selectedCommit) { _, newValue in
            commitOID = newValue
        }
        .onChange(of: reveal) { _, newValue in
            guard let target = newValue?.target(in: details.reference) else { return }
            pendingReveal = target
            revealMissing = false
            if target.choosesScope, target.commit != commitOID {
                commitOID = target.commit
            } else {
                resolveReveal()
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Picker("Diff scope", selection: Binding(get: { commitOID }, set: { oid in
                pendingReveal = nil
                commitOID = oid
            })) {
                Text("All commits").tag(String?.none)
                if let commitOID, commit == nil {
                    Text(verbatim: String(commitOID.prefix(8))).tag(String?.some(commitOID))
                }
                ForEach(commits) { entry in
                    Text(verbatim: "\(entry.id.prefix(8))  \(entry.title)").tag(String?.some(entry.id))
                }
            }
            .labelsHidden()
            .frame(maxWidth: 220)
            .accessibilityIdentifier("pr-code-commit-picker")
            if let commitError {
                Button {
                    if commitOID != nil, commit == nil { requestPage(1) }
                    else { commitAttempt += 1 }
                } label: {
                    Image(systemName: "exclamationmark.triangle")
                }
                .help(commitError.localizedDescription)
                .accessibilityLabel("Retry loading commits")
            }
            Spacer(minLength: 0)
            Menu {
                Picker("Diff layout", selection: $split) {
                    Text("Unified diff").tag(false)
                    Text("Split diff").tag(true)
                }
                Toggle("Wrap lines", isOn: $wrap)
                Toggle("Hide whitespace changes", isOn: $hideWhitespace)
                Toggle("Hide test files", isOn: $hideTests)
                Button("Refresh review annotations") { threadsAttempt += 1 }
            } label: {
                Image(systemName: "slider.horizontal.3").accessibilityLabel("Diff options")
            }
            .fixedSize()
            Link(destination: commitLink) {
                Image(systemName: "arrow.up.right.square").accessibilityLabel("Open files on GitHub")
            }
            .help("Open files on GitHub")
            .accessibilityIdentifier("pr-files-open")
        }
        .t3Font(.caption)
        .padding(8)
    }

    private var commitLink: URL {
        if let commit { return details.url.appendingPathComponent("commits").appendingPathComponent(commit.id) }
        return details.url.appendingPathComponent("files")
    }

    private var visibleFiles: [GitHubPullRequestFile] {
        files.filter { file in
            if revealedPath == file.path { return true }
            if hideTests && PullRequestFileTree.isTest(file.path) { return false }
            return filter.isEmpty || file.path.localizedCaseInsensitiveContains(filter)
                || file.previousPath?.localizedCaseInsensitiveContains(filter) == true
        }
    }

    private var fileList: some View {
        let rows = PullRequestFileTree.rows(for: visibleFiles.map(\.path), collapsed: filter.isEmpty ? collapsedFolders : [])
        let indexes = Dictionary(uniqueKeysWithValues: files.enumerated().map { ($1.path, $0) })
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Changed files").t3Font(.caption, weight: .semibold)
                Spacer(minLength: 0)
                Menu {
                    Button("Expand all folders") { collapsedFolders.removeAll() }
                    Button("Collapse all folders") {
                        collapsedFolders = Set(PullRequestFileTree.folders(for: files.map(\.path)))
                    }
                } label: { Image(systemName: "folder").accessibilityLabel("File tree options") }
                .fixedSize()
            }
            TextField("Filter files", text: $filter)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("pr-file-filter")
            if rows.isEmpty { Text("No files match the filter.").foregroundStyle(.secondary) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(rows) { row in
                            switch row.kind {
                            case .folder(let expanded):
                                folderRow(row, expanded: expanded)
                            case .file:
                                if let index = indexes[row.path] {
                                    fileRow(files[index], at: index, depth: row.depth)
                                }
                            }
                        }
                    }
                }
                .accessibilityLabel("Pull request #\(details.reference.number) files")
                .accessibilityIdentifier("pr-files-list")
                .onChange(of: fileRequest?.id, initial: true) {
                    if let path = fileRequest?.path { proxy.scrollTo(path, anchor: .center) }
                }
            }
            Divider()
            fileListFooter
        }
        .t3Font(.caption)
        .padding(8)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private func folderRow(_ row: PullRequestFileTree.Row, expanded: Bool) -> some View {
        Button {
            if expanded { collapsedFolders.insert(row.path) } else { collapsedFolders.remove(row.path) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right").imageScale(.small)
                Image(systemName: "folder")
                Text(verbatim: row.name).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, CGFloat(row.depth) * 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!filter.isEmpty)
        .accessibilityLabel(Text(verbatim: row.path))
    }

    private func fileRow(_ file: GitHubPullRequestFile, at index: Int, depth: Int) -> some View {
        let selected = fileRequest?.path == file.path
        return Button {
            pendingReveal = nil
            revealedPath = nil
            revealMissing = false
            open(file.path)
        } label: {
            HStack(alignment: .top, spacing: 4) {
                Image(systemName: viewed?.files[file.path] == .viewed ? "checkmark.circle.fill" : "doc")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: String(file.path.split(separator: "/").last ?? Substring(file.path)))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(file.statusLabel) · +\(file.additions) −\(file.deletions)")
                        .t3Font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .padding(.leading, CGFloat(depth) * 10 + 4)
            .background(selected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(file.path)
        .accessibilityLabel(Text(verbatim: file.path))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("pr-file-row-\(index)")
        .id(file.path)
    }

    private var fileListFooter: some View {
        VStack(alignment: .leading, spacing: 4) {
            Group {
                if let total { Text("\(files.count) of \(total) files") }
                else { Text("\(files.count) files") }
            }
            .accessibilityIdentifier("pr-files-count")
            if let viewed {
                let count = files.count(where: { viewed.files[$0.path] == .viewed })
                Text("\(count) of \(files.count) viewed").foregroundStyle(.secondary)
                if viewed.partial { Text("GitHub returned a partial viewed status list.").foregroundStyle(.secondary) }
            }
            if let viewedError {
                Button("Retry viewed status") { viewedAttempt += 1 }
                    .help(viewedError.localizedDescription)
            }
            if let threadsError {
                Button("Retry review annotations") { threadsAttempt += 1 }
                    .help(threadsError.localizedDescription)
            }
            if revealMissing { Text("The linked file is outside the available changes.").foregroundStyle(.secondary) }
            if loadingPage || pageError != nil {
                pageStatus
            } else if let nextPage {
                Button("Load more files") { requestPage(nextPage) }
                    .accessibilityIdentifier("pr-files-load-more")
            } else if let total, files.count < total {
                Text("GitHub returned a partial file list.").accessibilityIdentifier("pr-files-partial")
            }
        }
    }

    @ViewBuilder private var diff: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch filePhase {
            case .loading:
                if fileRequest == nil {
                    Text("Select a changed file").foregroundStyle(.secondary)
                } else {
                    ProgressView("Loading file diff…").controlSize(.small)
                        .accessibilityIdentifier("pr-file-diff-loading")
                }
            case .failed(let error):
                if error is GitHubPullRequestFilesError {
                    stale(error)
                } else {
                    Text(error.localizedDescription).accessibilityIdentifier("pr-file-diff-error")
                    Button("Retry") {
                        if let request = fileRequest { open(request.path, retryPatch: request.retryPatch, reveal: lineReveal) }
                    }
                    .accessibilityIdentifier("pr-file-diff-retry")
                }
            case .ready(let openFile):
                if let file = files.first(where: { $0.path == openFile.path }) {
                    fileDiff(file, openFile: openFile)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func fileDiff(_ file: GitHubPullRequestFile, openFile: OpenFile) -> some View {
        HStack {
            Button {
                foldedFile = foldedFile == file.path ? nil : file.path
            } label: {
                Image(systemName: foldedFile == file.path ? "chevron.right" : "chevron.down")
                    .accessibilityLabel(foldedFile == file.path ? "Expand file diff" : "Collapse file diff")
            }
            .buttonStyle(.plain)
            Text(verbatim: file.path)
                .t3Font(.callout, weight: .semibold)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("pr-file-diff-path")
            Spacer(minLength: 0)
            if let state = viewed?.files[file.path] {
                Toggle("Viewed", isOn: Binding(get: { state == .viewed }, set: { value in
                    Task { await mark(file, viewed: value) }
                }))
                .t3Font(.caption)
                .disabled(markingPath != nil)
                .accessibilityIdentifier("pr-file-viewed")
                if state == .dismissed {
                    Image(systemName: "arrow.clockwise").help("This file changed since you marked it viewed.")
                }
            }
        }
        if let previousPath = file.previousPath {
            Text("Previously \(previousPath)").t3Font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("pr-file-diff-previous-path")
        }
        if foldedFile != file.path, let snapshot {
            let selectedCommit = commit
            if let error = openFile.retryError {
                Text(error.localizedDescription).t3Font(.caption)
                    .accessibilityIdentifier("pr-file-diff-error")
            }
            PullRequestFileDiffView(
                file: file, patch: openFile.patch, diff: openFile.diff,
                reference: details.reference, head: details.headOID, commit: commitOID,
                markdownRevision: details.markdownRevision, markdownReader: reader,
                draft: reviewDraft ?? standaloneDraft, canStageNotes: reviewDraft != nil,
                threads: commitOID == nil ? reviewThreads(for: file) : [],
                split: split, wrap: wrap, hideWhitespace: hideWhitespace, reveal: lineReveal,
                retry: { open(file.path, retryPatch: true, reveal: lineReveal) },
                loadContext: { diff in
                    try await reader.pullRequestCodeContext(for: file, diff: diff, in: snapshot, commit: selectedCommit)
                },
                revisionChanged: { pageError = $0 }
            )
            .id(fileRequest?.id)
        }
    }

    private func reviewThreads(for file: GitHubPullRequestFile) -> [GitHubPullRequestCodeThread] {
        let direct = threads[file.path, default: []]
        guard let previous = file.previousPath, previous != file.path else { return direct }
        return direct + threads[previous, default: []]
    }

    @ViewBuilder private var emptyCatalog: some View {
        if pageError != nil {
            pageStatus.padding(12)
        } else if total == 0 || commitOID != nil {
            Text(commitOID == nil ? "This pull request has no file changes." : "This commit has no file changes.")
                .foregroundStyle(.secondary)
                .padding(12)
                .accessibilityIdentifier("pr-files-empty")
        } else {
            Text("GitHub returned a partial file list.").padding(12).accessibilityIdentifier("pr-files-partial")
        }
    }

    @ViewBuilder private var pageStatus: some View {
        if let pageError {
            VStack(alignment: .leading, spacing: 6) {
                Text(pageError.localizedDescription).accessibilityIdentifier("pr-files-error")
                Button("Retry") { requestPage(nextPage ?? 1) }
                    .accessibilityIdentifier("pr-files-retry")
            }
        } else {
            ProgressView(files.isEmpty ? "Loading changed files…" : "Loading more files…")
                .controlSize(.small).accessibilityIdentifier("pr-files-loading")
        }
    }

    private func stale(_ error: Error) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(error.localizedDescription).accessibilityIdentifier("pr-files-stale")
            Button("Load latest changes", action: refresh).accessibilityIdentifier("pr-files-refresh")
        }
        .padding(12)
    }

    @MainActor
    private func loadScope(_ requested: Scope) async {
        guard !Task.isCancelled else { return }
        catalogScope = requested
        files = []
        total = nil
        nextPage = nil
        pageRequest = nil
        pageError = nil
        loadingPage = true
        fileRequest = nil
        filePhase = .loading
        foldedFile = nil
        revealedPath = nil
        lineReveal = nil
        revealMissing = false
        if snapshot?.reference != requested.reference || snapshot?.head != requested.head {
            snapshot = nil
            commits = []
            commitError = nil
            viewed = nil
            viewedError = nil
            threads = [:]
            threadsError = nil
        }
        let request = PageRequest(scope: requested, page: 1)
        pageRequest = request
    }

    private func requestPage(_ number: Int) {
        pageError = nil
        loadingPage = true
        pageRequest = PageRequest(scope: scope, page: number)
    }

    @MainActor
    private func loadPage(_ request: PageRequest) async {
        guard scope == request.scope, pageRequest == request else { return }
        do {
            let revision: GitHubPullRequestCodeRevision
            if let snapshot {
                revision = snapshot
            } else {
                revision = try await reader.pullRequestCodeRevision(in: details)
                guard !Task.isCancelled, scope == request.scope, pageRequest == request else { return }
                snapshot = revision
                commitAttempt += 1
                viewedAttempt += 1
                threadsAttempt += 1
            }
            if request.scope.commit != nil, commit == nil {
                await loadCommits()
                guard !Task.isCancelled, scope == request.scope, pageRequest == request else { return }
                if let commitError { throw commitError }
                if commit == nil {
                    commitOID = nil
                    return
                }
            }
            let page = try await reader.pullRequestCodeFiles(in: revision, commit: commit, page: request.page)
            guard !Task.isCancelled, scope == request.scope, pageRequest == request else { return }
            let existing = Set(files.map(\.path))
            guard existing.isDisjoint(with: page.files.map(\.path)) else {
                throw GitHubReader.ReadError.invalidResponse(.pullRequests)
            }
            files.append(contentsOf: page.files)
            nextPage = page.nextPage
            total = page.total
            loadingPage = false
            resolveReveal()
        } catch {
            guard !Task.isCancelled, scope == request.scope, pageRequest == request else { return }
            pageError = error
            loadingPage = false
        }
    }

    private func resolveReveal() {
        guard catalogScope == scope, !loadingPage, pageError == nil,
              let target = pendingReveal, let file = target.file else { return }
        if let match = files.first(where: file.matches) {
            pendingReveal = nil
            revealedPath = match.path
            for folder in PullRequestFileTree.parents(of: match.path) { collapsedFolders.remove(folder) }
            open(match.path, reveal: target)
        } else if let nextPage {
            requestPage(nextPage)
        } else {
            pendingReveal = nil
            revealMissing = true
        }
    }

    private func open(_ path: String, retryPatch: Bool = false, reveal: PullRequestCodeReveal.Target? = nil) {
        browsingFiles = false
        filePhase = .loading
        foldedFile = nil
        lineReveal = reveal
        fileRequest = FileRequest(scope: scope, path: path, retryPatch: retryPatch)
    }

    @MainActor
    private func loadFile(_ request: FileRequest) async {
        guard scope == request.scope, fileRequest == request, let snapshot,
              let file = files.first(where: { $0.path == request.path }) else { return }
        do {
            var patch: GitHubPullRequestFile.Patch
            if request.retryPatch {
                patch = try await reader.retryPullRequestCodePatch(file, in: snapshot, commit: commit)
            } else {
                try await reader.validatePullRequestCodeRevision(snapshot)
                patch = file.patch
                if patch == .unavailable, file.additions == 0, file.deletions == 0 {
                    do {
                        let recovered = try await reader.retryPullRequestCodePatch(file, in: snapshot, commit: commit)
                        if recovered == .binary { patch = recovered }
                    } catch let error as GitHubPullRequestFilesError {
                        throw error
                    } catch {
                        try Task.checkCancellation()
                    }
                }
            }
            guard !Task.isCancelled, scope == request.scope, fileRequest == request else { return }
            filePhase = .ready(OpenFile(path: file.path, patch: patch))
        } catch {
            guard !Task.isCancelled, scope == request.scope, fileRequest == request else { return }
            if error is GitHubPullRequestFilesError {
                pageError = error
                filePhase = .failed(error)
            } else if request.retryPatch {
                filePhase = .ready(OpenFile(path: file.path, patch: file.patch, retryError: error))
            } else {
                filePhase = .failed(error)
            }
        }
    }

    @MainActor
    private func loadCommits() async {
        guard let snapshot else { return }
        let result = await Result { try await reader.pullRequestCodeCommits(in: snapshot) }
        guard !Task.isCancelled, self.snapshot == snapshot else { return }
        switch result {
        case .success(let commits): self.commits = commits; commitError = nil
        case .failure(let error): commitError = error
        }
    }

    @MainActor
    private func loadViewed() async {
        guard let snapshot else { return }
        let result = await Result { try await reader.pullRequestCodeViewedFiles(in: snapshot) }
        guard !Task.isCancelled, self.snapshot == snapshot else { return }
        switch result {
        case .success(let state): viewed = state; viewedError = nil
        case .failure(let error): viewedError = error
        }
    }

    @MainActor
    private func loadThreads() async {
        guard let snapshot else { return }
        let result = await Result { try await reader.pullRequestCodeThreads(in: snapshot) }
        guard !Task.isCancelled, self.snapshot == snapshot else { return }
        switch result {
        case .success(let notes): threads = Dictionary(grouping: notes, by: \.path); threadsError = nil
        case .failure(let error): threadsError = error
        }
    }

    @MainActor
    private func mark(_ file: GitHubPullRequestFile, viewed value: Bool) async {
        guard let state = viewed, let snapshot, markingPath == nil else { return }
        markingPath = file.path
        defer { markingPath = nil }
        do {
            try await reader.setPullRequestCodeFileViewed(file, viewed: value, in: snapshot, using: state)
            guard self.snapshot == snapshot else { return }
            viewed?.files[file.path] = value ? .viewed : .unviewed
            viewedError = nil
            if value, fileRequest?.path == file.path { foldedFile = file.path }
        } catch {
            guard self.snapshot == snapshot else { return }
            if error is GitHubPullRequestFilesError { pageError = error }
            viewedError = error
        }
    }
}

private extension Result where Failure == Error {
    init(_ operation: () async throws -> Success) async {
        do { self = .success(try await operation()) }
        catch { self = .failure(error) }
    }
}

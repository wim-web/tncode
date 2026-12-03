import Foundation
import Observation

@MainActor @Observable
final class PullRequestCodeSession {
    struct Identity: Equatable {
        let reference: GitHubPullRequestReference
        let directory: String
        let head: String
        let baseOID: String?
        let changedFiles: Int?
        let baseRef: String

        init(reader: GitHubReader, details: GitHubPullRequestDetails) {
            reference = details.reference
            directory = reader.directory
            head = details.headOID
            baseOID = details.baseOID
            changedFiles = details.changedFiles
            baseRef = details.baseRef
        }
    }

    struct Selection: Equatable {
        let path: String
        let target: PullRequestCodeReveal.Target?
        let id = UUID()
    }

    final class Document {
        let patch: GitHubPullRequestFile.Patch
        let diff: PullRequestDiff?

        init(_ patch: GitHubPullRequestFile.Patch) {
            self.patch = patch
            if case .text(let text, _) = patch { diff = PullRequestDiff(text) }
            else { diff = nil }
        }
    }

    private(set) var identity: Identity?
    private(set) var snapshot: GitHubPullRequestCodeRevision?
    private(set) var commitOID: String?
    private(set) var files: [GitHubPullRequestFile] = []
    private(set) var commits: [GitHubPullRequestCodeCommit] = []
    private(set) var nextPage: Int?
    private(set) var total: Int?
    private(set) var loadingPage = false
    var pageError: Error?
    private(set) var commitError: Error?
    private(set) var viewedError: Error?
    private(set) var threadsError: Error?
    private(set) var viewed: GitHubPullRequestViewedFiles?
    private(set) var threads: [String: [GitHubPullRequestCodeThread]]?
    private(set) var annotationRevision = 0
    private(set) var markingPath: String?
    private(set) var selection: Selection?
    private(set) var revealMissing = false
    private(set) var collapseByDefault = true
    private var foldExceptions: Set<String> = []

    func isFolded(_ path: String) -> Bool { collapseByDefault != foldExceptions.contains(path) }

    func setFolded(_ folded: Bool, path: String) {
        if folded == collapseByDefault { foldExceptions.remove(path) }
        else { foldExceptions.insert(path) }
    }

    func foldAll(_ folded: Bool) {
        collapseByDefault = folded
        foldExceptions.removeAll()
    }

    var scrollPath: String?
    var filter = ""
    var collapsedFolders: Set<String> = []

    private var pageLoaded = false
    private var commitsLoaded = false
    private var pageTask: Task<Void, Never>?
    private var commitsTask: Task<Void, Never>?
    private var generation = UUID()
    private var scopeGeneration = UUID()
    private var lastReveal: PullRequestCodeReveal?
    private var lastExternalCommit: String?
    private var pendingReveal: PullRequestCodeReveal.Target?
    private let documents: NSCache<NSString, Document> = {
        let cache = NSCache<NSString, Document>()
        cache.countLimit = 32
        return cache
    }()
    private var recoveredPaths: [String] = []
    private var recovered: [String: Document] = [:]
    private(set) var retryErrors: [String: Error] = [:]
    private(set) var retrying: Set<String> = []

    var commit: GitHubPullRequestCodeCommit? { commits.first { $0.id == commitOID } }

    func document(for file: GitHubPullRequestFile) -> Document {
        if let saved = recovered[file.path] ?? documents.object(forKey: file.path as NSString) { return saved }
        let document = Document(file.patch)
        documents.setObject(document, forKey: file.path as NSString)
        return document
    }

    func invalidate() {
        generation = UUID()
        identity = nil
        snapshot = nil
        commitOID = nil
        commitsTask?.cancel()
        commitsTask = nil
        commitsLoaded = false
        commits = []
        viewed = nil
        threads = nil
        viewedError = nil
        threadsError = nil
        commitError = nil
        markingPath = nil
        lastReveal = nil
        lastExternalCommit = nil
        filter = ""
        resetScope()
    }

    private func resetScope() {
        scopeGeneration = UUID()
        pageTask?.cancel()
        pageTask = nil
        pageLoaded = false
        loadingPage = false
        files = []
        total = nil
        nextPage = nil
        pageError = nil
        foldAll(true)
        collapsedFolders = []
        selection = nil
        scrollPath = nil
        pendingReveal = nil
        revealMissing = false
        documents.removeAllObjects()
        recovered = [:]
        recoveredPaths.removeAll()
        retryErrors = [:]
        retrying = []
    }

    private func prepare(reader: GitHubReader, details: GitHubPullRequestDetails) {
        let key = Identity(reader: reader, details: details)
        if key != identity {
            invalidate()
            identity = key
        }
    }

    func prefetch(reader: GitHubReader, details: GitHubPullRequestDetails) async {
        guard !Task.isCancelled else { return }
        prepare(reader: reader, details: details)
        if !pageLoaded { await loadPage(1, reader: reader, details: details) }
    }

    func activate(reader: GitHubReader, details: GitHubPullRequestDetails,
                  selectedCommit: String?, reveal: PullRequestCodeReveal?) async {
        guard !Task.isCancelled else { return }
        prepare(reader: reader, details: details)
        if reveal != lastReveal, let target = reveal?.target(in: details.reference) {
            if target.choosesScope { selectCommit(target.commit) }
            pendingReveal = target
            revealMissing = false
        } else if selectedCommit != lastExternalCommit {
            selectCommit(selectedCommit)
        }
        lastReveal = reveal
        lastExternalCommit = selectedCommit
        await loadSelection(reader: reader, details: details)
    }

    func revealCached(_ reveal: PullRequestCodeReveal) {
        guard let identity, pageError == nil,
              let target = reveal.target(in: identity.reference), target.commit == commitOID,
              let requested = target.file, let file = files.first(where: requested.matches) else { return }
        select(path: file.path, target: target)
        lastReveal = reveal
        lastExternalCommit = target.commit
    }

    func selectCommit(_ oid: String?) {
        guard oid != commitOID else { return }
        commitOID = oid
        resetScope()
    }

    func select(path: String, target: PullRequestCodeReveal.Target? = nil) {
        pendingReveal = nil
        revealMissing = false
        setFolded(false, path: path)
        collapsedFolders.subtract(PullRequestFileTree.parents(of: path))
        scrollPath = path
        selection = Selection(path: path, target: target)
    }

    func loadSelection(reader: GitHubReader, details: GitHubPullRequestDetails) async {
        let scope = scopeGeneration
        if !pageLoaded { await loadPage(1, reader: reader, details: details) }
        while scopeGeneration == scope, !Task.isCancelled, pageError == nil, let target = pendingReveal, let file = target.file {
            if let match = files.first(where: file.matches) {
                select(path: match.path, target: target)
            } else if let nextPage {
                await loadPage(nextPage, reader: reader, details: details)
            } else {
                pendingReveal = nil
                revealMissing = true
            }
        }
    }

    func loadPage(_ page: Int, reader: GitHubReader, details: GitHubPullRequestDetails) async {
        if let pageTask { return await pageTask.value }
        guard page == (nextPage ?? 1), page != 1 || !pageLoaded else { return }
        let scope = scopeGeneration
        pageError = nil
        loadingPage = true
        let task = Task {
            defer {
                if scope == scopeGeneration { pageTask = nil; loadingPage = false }
            }
            do {
                let revision: GitHubPullRequestCodeRevision
                let result: GitHubPullRequestCodePage
                if snapshot == nil && commitOID == nil && page == 1 {
                    (revision, result) = try await reader.firstPullRequestCodePage(in: details)
                } else {
                    if let snapshot { revision = snapshot }
                    else { revision = try await reader.pullRequestCodeRevision(in: details) }
                    guard scope == scopeGeneration else { return }
                    snapshot = revision
                    if commitOID != nil && commit == nil {
                        await loadCommits(reader: reader)
                        guard scope == scopeGeneration else { return }
                        if let commitError { throw commitError }
                        if commit == nil {
                            selectCommit(nil)
                            await loadSelection(reader: reader, details: details)
                            return
                        }
                    }
                    result = try await reader.pullRequestCodeFiles(in: revision, commit: commit, page: page)
                }
                guard scope == scopeGeneration else { return }
                guard Set(files.map(\.path)).isDisjoint(with: result.files.map(\.path)) else {
                    throw GitHubReader.ReadError.invalidResponse(.pullRequests)
                }
                snapshot = revision
                files.append(contentsOf: result.files)
                nextPage = result.nextPage
                total = result.total
                pageLoaded = true
            } catch {
                if scope == scopeGeneration { pageError = error }
            }
        }
        pageTask = task
        await task.value
    }

    func loadCommits(reader: GitHubReader) async {
        if let commitsTask { return await commitsTask.value }
        guard let snapshot, !commitsLoaded else { return }
        let key = generation
        let task = Task {
            defer { if generation == key { commitsTask = nil } }
            do {
                let result = try await reader.pullRequestCodeCommits(in: snapshot)
                guard generation == key else { return }
                commits = result
                commitError = nil
                commitsLoaded = true
            } catch {
                guard generation == key else { return }
                commitError = error
                if error is GitHubPullRequestFilesError { pageError = error }
            }
        }
        commitsTask = task
        await task.value
    }

    func loadViewed(reader: GitHubReader) async {
        guard let snapshot, viewed == nil else { return }
        let key = generation
        do {
            let state = try await reader.pullRequestCodeViewedFiles(in: snapshot)
            guard generation == key, !Task.isCancelled else { return }
            viewed = state
            viewedError = nil
        } catch {
            guard generation == key, !Task.isCancelled else { return }
            viewedError = error
            if error is GitHubPullRequestFilesError { pageError = error }
        }
    }

    func loadThreads(reader: GitHubReader, refresh: Bool = false) async {
        guard let snapshot, threads == nil || refresh else { return }
        let key = generation
        let revision = annotationRevision
        do {
            let notes = try await reader.pullRequestCodeThreads(in: snapshot)
            guard generation == key, annotationRevision == revision, !Task.isCancelled else { return }
            threads = Dictionary(grouping: notes, by: \.path)
            threadsError = nil
        } catch {
            guard generation == key, annotationRevision == revision, !Task.isCancelled else { return }
            threadsError = error
            if error is GitHubPullRequestFilesError { pageError = error }
        }
    }

    func invalidateAnnotations() {
        threads = nil
        threadsError = nil
        annotationRevision += 1
    }

    func retryPatch(_ file: GitHubPullRequestFile, reader: GitHubReader) async {
        guard let snapshot, retrying.insert(file.path).inserted else { return }
        let scope = scopeGeneration
        defer { if scopeGeneration == scope { retrying.remove(file.path) } }
        do {
            let patch = try await reader.retryPullRequestCodePatch(file, in: snapshot, commit: commit)
            guard scope == scopeGeneration else { return }
            recoveredPaths.removeAll { $0 == file.path }
            recoveredPaths.append(file.path)
            if recoveredPaths.count > 8 { recovered.removeValue(forKey: recoveredPaths.removeFirst()) }
            recovered[file.path] = Document(patch)
            retryErrors.removeValue(forKey: file.path)
        } catch {
            guard scope == scopeGeneration else { return }
            retryErrors[file.path] = error
            if error is GitHubPullRequestFilesError { pageError = error }
        }
    }

    func mark(_ file: GitHubPullRequestFile, viewed value: Bool, reader: GitHubReader) async {
        guard let state = viewed, let snapshot, markingPath == nil else { return }
        let key = generation
        let scope = scopeGeneration
        markingPath = file.path
        defer { if generation == key { markingPath = nil } }
        do {
            try await reader.setPullRequestCodeFileViewed(file, viewed: value, in: snapshot, using: state)
            guard generation == key else { return }
            viewed?.files[file.path] = value ? .viewed : .unviewed
            viewedError = nil
            if value && scope == scopeGeneration { setFolded(true, path: file.path) }
        } catch {
            guard generation == key else { return }
            viewedError = error
            if error is GitHubPullRequestFilesError { pageError = error }
        }
    }
}

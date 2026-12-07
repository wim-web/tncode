import Combine
import Foundation

struct PullRequestProjectSource: Hashable, Sendable {
    let projectID: UUID
    let title: String
    let directory: String
}

struct PullRequestRepositorySource: Hashable, Sendable {
    let project: PullRequestProjectSource
    let repository: GitHubRepository
}

enum PullRequestListFacet: String, Hashable, Sendable {
    case author, reviewer, label

    var title: String {
        switch self {
        case .author: String(localized: "Author")
        case .reviewer: String(localized: "Reviewer")
        case .label: String(localized: "Labels")
        }
    }
}

@MainActor
final class PullRequestListModel: ObservableObject {
    struct Request: Equatable {
        let id = UUID()
        let query: PullRequestListQuery
        let sources: [PullRequestRepositorySource]
        let more: Bool
    }

    struct Tab: Identifiable, Equatable {
        let reference: GitHubPullRequestReference
        let source: PullRequestRepositorySource
        var id: GitHubPullRequestReference { reference }
    }

    private struct RepoPage {
        var entries: [PullRequestListEntry] = []
        var cursor: String?
        var error: String?
    }

    @Published private(set) var preferences: PullRequestListPreferences
    @Published private(set) var views: [PullRequestSavedView]
    @Published private(set) var selectedViewID: UUID?
    @Published private(set) var repositories: [PullRequestRepositorySource] = []
    @Published private(set) var tabs: [Tab] = []
    @Published private(set) var selected: Tab?
    @Published var detailsMaximized = false
    @Published private(set) var discovering = true
    @Published private(set) var loadError: String?
    @Published private(set) var request: Request?
    @Published private var pages: [GitHubRepository: RepoPage] = [:]

    private let store: PullRequestViewStore
    private let makeReader: (String) -> GitHubReader
    private var discoveryID: UUID?
    private var loadedBaseline: [GitHubRepository: [PullRequestListEntry]] = [:]

    var scopedSources: [PullRequestRepositorySource] {
        sources(matching: (try? PullRequestListQuery(preferences))?.repositories ?? [])
    }

    var entries: [PullRequestListEntry] {
        let query = try? PullRequestListQuery(preferences)
        return scopedSources.flatMap { source in
            let remote = pages[source.repository]?.entries ?? []
            guard let query, !query.text.isEmpty, let baseline = loadedBaseline[source.repository] else { return remote }
            let seen = Set(remote.map(\.id))
            return remote + baseline.filter { !seen.contains($0.id) && query.matchesLoaded($0) }
        }
    }

    var groups: [PullRequestListGroup] {
        guard let query = try? PullRequestListQuery(preferences) else { return [] }
        return PullRequestListGroup.make(from: entries, query: query, sort: preferences.sort)
    }

    var canLoadMore: Bool {
        scopedSources.contains { pages[$0.repository]?.cursor != nil }
    }

    var pageErrors: [String] {
        scopedSources.compactMap { source in
            pages[source.repository]?.error.map { "\(source.repository.slug) · \($0)" }
        }
    }

    var activeSavedView: PullRequestSavedView? {
        views.first { $0.id == selectedViewID } ?? views.first { $0.preferences.matches(preferences) }
    }

    init(store: PullRequestViewStore? = nil, makeReader: @escaping (String) -> GitHubReader) {
        let store = store ?? PullRequestViewStore()
        self.store = store
        self.makeReader = makeReader
        let state = store.read()
        preferences = state.preferences
        views = state.views
        countChanges(as: "PullRequestListModel change")
    }

    func discover(_ projects: [PullRequestProjectSource]) async {
        let discovery = UUID()
        discoveryID = discovery
        discovering = true
        request = nil
        let found = await collect(projects, directory: \.directory) { _, reader in
            try await reader.repository()
        }
        guard discoveryID == discovery, !Task.isCancelled else { return }
        loadedBaseline = [:]
        repositories = zip(projects, found).compactMap { project, result in
            (try? result.get()).map { .init(project: project, repository: $0) }
        }
        discovering = false
        reload()
    }

    func reader(for source: PullRequestRepositorySource) -> GitHubReader {
        makeReader(source.project.directory)
    }

    func update(removing keys: Set<String> = [], _ edit: (inout PullRequestListPreferences) -> Void) {
        var next = preferences
        if !keys.isEmpty { next.text = PullRequestListQuery.removing(keys, from: next.text) }
        edit(&next)
        next.text = String(next.text.prefix(200))
        apply(next)
    }

    func reload() {
        guard !discovering else { return }
        pages = [:]
        start(more: false)
    }

    func loadMore() {
        guard request == nil, !discovering && canLoadMore else { return }
        start(more: true)
    }

    func load(_ work: Request?) async {
        guard let work, request == work, !Task.isCancelled else { return }
        let sources = work.sources
        let cursors = pages.compactMapValues(\.cursor)
        do {
            let viewer: String
            if work.query.needsViewer, let source = sources.first {
                viewer = try await reader(for: source).pullRequestListViewer()
            } else {
                viewer = ""
            }
            let results = await collect(sources, directory: \.project.directory) { source, reader in
                return try await reader.pullRequestList(work.query, in: source.repository, viewer: viewer,
                                                        after: cursors[source.repository])
            }
            guard request == work, !Task.isCancelled else { return }
            for (source, result) in zip(sources, results) {
                let repository = source.repository
                var page = pages[repository] ?? RepoPage()
                switch result {
                case .success(let response):
                    let existing = Set(page.entries.map(\.id))
                    page.entries += response.entries.filter { !existing.contains($0.id) }
                    page.cursor = response.nextCursor
                    page.error = nil
                    if !work.query.searchesHost { loadedBaseline[repository] = page.entries }
                case .failure(let error):
                    page.error = error.localizedDescription
                }
                pages[repository] = page
            }
        } catch {
            guard request == work, !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
        request = nil
    }

    func filterOptions(_ facet: PullRequestListFacet, matching text: String) async throws -> GitHubPullRequestFilterOptions {
        let current = scopedSources
        let known: [String] = entries.flatMap { entry in
            switch facet {
            case .author: [entry.details.author?.login].compactMap { $0 }
            case .reviewer: entry.details.reviewerNames
            case .label: entry.details.labelNames
            }
        }.filter { text.isEmpty || $0.localizedCaseInsensitiveContains(text) }
        let results = await collect(current, directory: \.project.directory) { source, reader in
            return try await reader.pullRequestFilterOptions(facet == .label ? .label : .author,
                                                              matching: text, in: source.repository)
        }
        try Task.checkCancellation()
        let hosted = results.compactMap { try? $0.get() }
        if known.isEmpty, hosted.isEmpty, let first = results.first { _ = try first.get() }
        let values = GitHubPullRequestFilterOptions.unique(known + hosted.flatMap(\.values))
        return .init(values: values.sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                     hasMore: hosted.contains(where: \.hasMore) || hosted.count < results.count)
    }

    @discardableResult
    func show(_ reference: GitHubPullRequestReference, borrowing project: PullRequestRepositorySource? = nil) -> Bool {
        if let tab = tabs.first(where: { $0.id == reference }) {
            selected = tab
            return true
        }
        guard let source = (scopedSources + repositories).first(where: { $0.repository == reference.repository }) ?? project else {
            return false
        }
        let tab = Tab(reference: reference, source: source)
        tabs.append(tab)
        selected = tab
        return true
    }

    func select(_ tab: Tab) {
        guard tabs.contains(tab) else { return }
        selected = tab
    }

    func hideDetails() {
        selected = nil
        detailsMaximized = false
    }

    func close(_ tab: Tab) {
        guard let index = tabs.firstIndex(of: tab) else { return }
        tabs.remove(at: index)
        if selected == tab {
            if tabs.isEmpty { hideDetails() }
            else { selected = tabs[min(index, tabs.count - 1)] }
        }
    }

    func closeOthers(_ tab: Tab) {
        guard tabs.contains(tab) else { return }
        tabs = [tab]
        selected = tab
    }

    func closeToRight(of tab: Tab) {
        guard let index = tabs.firstIndex(of: tab), index + 1 < tabs.count else { return }
        tabs.removeSubrange((index + 1)...)
        if let selected, !tabs.contains(selected) { self.selected = tab }
    }

    func closeAll() {
        tabs = []
        hideDetails()
    }

    func applyView(_ view: PullRequestSavedView) {
        selectedViewID = view.id
        apply(view.preferences)
    }

    func saveView(named rawName: String, renaming id: UUID? = nil) -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 80,
              !views.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            return false
        }
        if let id {
            guard let index = views.firstIndex(where: { $0.id == id }) else { return false }
            views[index].name = name
        } else {
            let view = PullRequestSavedView(id: UUID(), name: name, preferences: preferences)
            views.append(view)
            selectedViewID = view.id
        }
        persist()
        return true
    }

    func updateView(_ view: PullRequestSavedView) {
        guard let index = views.firstIndex(where: { $0.id == view.id }) else { return }
        views[index].preferences = preferences
        persist()
    }

    func deleteView(_ view: PullRequestSavedView) {
        views.removeAll { $0.id == view.id }
        if selectedViewID == view.id { selectedViewID = nil }
        persist()
    }

    private func apply(_ next: PullRequestListPreferences) {
        guard preferences != next else { return }
        let old = preferences
        preferences = next
        persist()
        if old.projectID != next.projectID || old.repository != next.repository
            || (try? PullRequestListQuery(old)) != (try? PullRequestListQuery(next)) {
            reload()
        }
    }

    private func persist() {
        store.write(.init(preferences: preferences, views: views))
    }

    private func sources(matching repositories: Set<String>) -> [PullRequestRepositorySource] {
        var seen = Set<GitHubRepository>()
        return self.repositories.filter { source in
            (preferences.projectID == nil || preferences.projectID == source.project.projectID)
                && (repositories.isEmpty
                    ? preferences.repository == nil || preferences.repository == source.repository.slug
                    : repositories.contains(source.repository.slug))
                && seen.insert(source.repository).inserted
        }
    }

    private func start(more: Bool) {
        do {
            let query = try PullRequestListQuery(preferences)
            let sources = sources(matching: query.repositories).filter {
                !more || pages[$0.repository]?.cursor != nil
            }
            loadError = nil
            request = sources.isEmpty ? nil : Request(query: query, sources: sources, more: more)
        } catch {
            loadError = error.localizedDescription
            request = nil
        }
    }

    private func collect<Source: Sendable, Value: Sendable>(
        _ sources: [Source], directory: KeyPath<Source, String>,
        read: @escaping @Sendable (Source, GitHubReader) async throws -> Value
    ) async -> [Result<Value, any Error>] {
        var results: [Result<Value, any Error>] = []
        for offset in stride(from: 0, to: sources.count, by: 6) {
            if Task.isCancelled { break }
            let batch = sources[offset..<min(offset + 6, sources.count)].map { ($0, makeReader($0[keyPath: directory])) }
            let completed = await withTaskGroup(of: (Int, Result<Value, any Error>).self) { group in
                for (index, (source, reader)) in batch.enumerated() {
                    group.addTask {
                        do { return (index, .success(try await read(source, reader))) }
                        catch { return (index, .failure(error)) }
                    }
                }
                var values: [(Int, Result<Value, any Error>)] = []
                for await result in group { values.append(result) }
                return values.sorted { $0.0 < $1.0 }.map(\.1)
            }
            results += completed
        }
        return results
    }
}

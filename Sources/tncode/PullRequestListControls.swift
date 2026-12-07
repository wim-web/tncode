import SwiftUI

struct PullRequestListFiltersView: View {
    @ObservedObject var model: PullRequestListModel
    @State private var isPresented = false

    private var preferences: PullRequestListPreferences { model.preferences }
    private var parsed: PullRequestListQuery? { try? PullRequestListQuery(preferences) }
    private var allowedProjects: [PullRequestRepositorySource] {
        model.repositories.filter { source in
            preferences.repository == nil || preferences.repository == source.repository.slug
        }
    }
    private var allowedRepositories: [String] {
        Set(model.repositories.filter { source in
            preferences.projectID == nil || preferences.projectID == source.project.projectID
        }.map(\.repository.slug)).sorted()
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListFiltersView.body")
        Button { isPresented.toggle() } label: {
            Label("Filters and sort", systemImage: "line.3.horizontal.decrease")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(T3SmallButtonStyle())
        .help("Filters and sort")
        .accessibilityIdentifier("pr-list-filters")
        .t3Popup(isPresented: $isPresented, placement: T3PopupPlacement(align: .end)) {
            filters
                .t3Font(.callout)
                .padding(10)
                .frame(width: 265)
                .t3PopupSurface()
        }
    }

    private var filters: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListFiltersView.filters")
        return VStack(alignment: .leading, spacing: 8) {
            control("Project") {
                T3Select("Project", selection: Binding(
                    get: { preferences.projectID },
                    set: { id in model.update { $0.projectID = id } }
                ), options: [(nil, String(localized: "All projects"))]
                    + allowedProjects.map { (Optional($0.project.projectID), $0.project.title) }, verbatim: true)
                .accessibilityIdentifier("pr-project-filter")
            }
            control("Repository") {
                let repos = allowedRepositories
                let typed = parsed?.repositories ?? []
                let active = typed.count == 1 ? typed.first : preferences.repository
                T3Select("Repository", selection: Binding(
                    get: { active },
                    set: { slug in model.update(removing: ["repo"]) { $0.repository = slug } }
                ), options: [(nil, String(localized: "All repositories"))] + repos.map { (Optional($0), $0) },
                         verbatim: true)
                .accessibilityIdentifier("pr-repository-filter")
            }
            control("Sort") {
                T3Select("Sort", selection: Binding(
                    get: { preferences.sort }, set: { sort in model.update { $0.sort = sort } }
                ), options: PullRequestListSort.allCases.map { ($0, $0.title) }, verbatim: true)
                .accessibilityIdentifier("pr-sort")
            }
            Divider()
            control("Draft") {
                optionalChoice("Draft", values: PullRequestDraftFilter.allCases.map { ($0, $0.title) },
                               selection: parsed?.draft ?? preferences.draft, id: "pr-draft-filter") { value in
                    model.update(removing: ["draft"]) { $0.draft = value }
                }
            }
            control("Review") {
                optionalChoice("Review", values: PullRequestReviewFilter.allCases.map { ($0, $0.title) },
                               selection: parsed?.review ?? preferences.review, id: "pr-review-filter") { value in
                    model.update(removing: ["review"]) { $0.review = value }
                }
            }
            control("Checks") {
                optionalChoice("Checks", values: PullRequestChecksFilter.allCases.map { ($0, $0.title) },
                               selection: parsed?.checks ?? preferences.checks, id: "pr-checks-filter") { value in
                    model.update(removing: ["checks", "status"]) { $0.checks = value }
                }
            }
            facet(.author, selection: [parsed?.author ?? preferences.author].compactMap { $0 })
            facet(.reviewer, selection: [parsed?.reviewer ?? preferences.reviewer].compactMap { $0 })
            facet(.label, selection: parsed?.labelGroups.flatMap { $0 } ?? preferences.labels)
            if preferences != PullRequestListPreferences() {
                Divider()
                Button("Reset pull request filters") { model.update { $0 = .init() } }
                    .buttonStyle(T3SmallButtonStyle())
            }
        }
    }

    private func control<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListFiltersView.control")
        return HStack(spacing: 6) {
            Text(localized: title)
            Spacer(minLength: 0)
            content()
        }
    }

    private func optionalChoice<Value: Hashable>(
        _ title: String, values: [(Value, String)], selection: Value?, id: String, change: @escaping (Value?) -> Void
    ) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListFiltersView.optionalChoice")
        return T3Select(title, selection: Binding(get: { selection }, set: change),
                 options: [(nil, String(localized: "Any"))] + values.map { (Optional($0.0), $0.1) }, verbatim: true)
        .accessibilityIdentifier(id)
    }

    private func facet(_ kind: PullRequestListFacet, selection: [String]) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListFiltersView.facet")
        return PullRequestFacetPicker(kind: kind, selected: selection, scope: model.scopedSources,
                               load: { try await model.filterOptions(kind, matching: $0) }) { choice in
            switch kind {
            case .author:
                model.update(removing: ["author"]) { $0.author = choice }
            case .reviewer:
                model.update(removing: ["reviewer", "review-requested", "team-review-requested"]) { $0.reviewer = choice }
            case .label:
                model.update(removing: ["label"]) { next in
                    guard let choice else {
                        next.labels = []
                        return
                    }
                    next.labels = GitHubPullRequestFilterOptions.unique(selection)
                    if let index = next.labels.firstIndex(where: { $0.caseInsensitiveCompare(choice) == .orderedSame }) {
                        next.labels.remove(at: index)
                    } else if next.labels.count < 10 {
                        next.labels.append(choice)
                    }
                }
            }
        }
    }
}

private struct PullRequestFacetPicker: View {
    private struct Request: Hashable {
        let scope: [PullRequestRepositorySource]
        let text: String
    }

    let kind: PullRequestListFacet
    let selected: [String]
    let scope: [PullRequestRepositorySource]
    let load: (String) async throws -> GitHubPullRequestFilterOptions
    let choose: (String?) -> Void
    @FocusState private var searchFocused: Bool
    @State private var isPresented = false
    @State private var text = ""
    @State private var options: GitHubPullRequestFilterOptions?
    @State private var error: String?

    private var subtitle: String {
        if selected.isEmpty { return String(localized: "Any") }
        if kind == .label { return String(localized: "\(selected.count) selected") }
        return selected[0]
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFacetPicker.body")
        HStack {
            Text(kind.title)
            Spacer()
            Button { isPresented.toggle() } label: {
                HStack(spacing: 6) {
                    Text(verbatim: subtitle).lineLimit(1)
                    LucideIcon(.chevronDown, size: 14)
                }
            }
            .buttonStyle(T3SmallButtonStyle())
            .accessibilityLabel(kind.title)
            .accessibilityIdentifier("pr-\(kind.rawValue)-filter")
            .t3Popup(isPresented: $isPresented, placement: T3PopupPlacement(align: .end)) {
                choices
                    .t3Font(.callout)
                    .padding(10)
                    .frame(width: 250)
                    .t3PopupSurface()
            }
        }
    }

    private var choices: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFacetPicker.choices")
        let request = Request(scope: scope, text: String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)))
        let typed = request.text
        let ownAccount = kind == .label ? [] : ["@me"]
        let values = GitHubPullRequestFilterOptions.unique(selected + ownAccount + (options?.values ?? []))
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Search filter options", text: $text)
                .textFieldStyle(T3TextFieldStyle())
                .focused($searchFocused)
                .onSubmit { if permitsManualChoice(typed) { select(typed) } }
            option(String(localized: "Any"), value: nil)
            if permitsManualChoice(typed), !values.contains(where: { $0.caseInsensitiveCompare(typed) == .orderedSame }) {
                option(typed, value: typed)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(values, id: \.self) { value in option(value, value: value) }
                }
            }
            .frame(maxHeight: 185)
            if let error { Text(error).foregroundStyle(.secondary) }
            else if options == nil { ProgressView().controlSize(.small) }
            else if options?.hasMore == true { Text("Type to find more options").foregroundStyle(.secondary) }
        }
        .task(id: request) {
            options = nil
            error = nil
            do {
                if !typed.isEmpty { try await Task.sleep(for: .milliseconds(200)) }
                let result = try await load(typed)
                try Task.checkCancellation()
                options = result
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .onAppear { searchFocused = true }
    }

    private func permitsManualChoice(_ value: String) -> Bool {
        guard !value.isEmpty, value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return false
        }
        return kind == .label || value.wholeMatch(of: #/@?[A-Za-z0-9_.-]+(?:\/[A-Za-z0-9_.-]+)?/#) != nil
    }

    private func select(_ value: String?) {
        choose(value)
        if kind != .label { isPresented = false }
    }

    private func option(_ title: String, value: String?) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestFacetPicker.option")
        let active = value.map { candidate in
            selected.contains { $0.caseInsensitiveCompare(candidate) == .orderedSame }
        } ?? selected.isEmpty
        return Button { select(value) } label: {
            HStack(spacing: 6) {
                Image(systemName: active ? "checkmark.circle.fill" : "circle").foregroundStyle(.secondary)
                Text(verbatim: title).lineLimit(1)
            }
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct PullRequestSavedViewsMenu: View {
    private struct Editor: Identifiable {
        let id = UUID()
        let view: PullRequestSavedView?
    }

    @ObservedObject var model: PullRequestListModel
    @State private var editor: Editor?
    @State private var name = ""
    @State private var invalidName = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestSavedViewsMenu.body")
        Menu {
            ForEach(model.views) { view in
                Button { model.applyView(view) } label: {
                    if view.preferences.matches(model.preferences) { Label(view.name, systemImage: "checkmark") }
                    else { Text(verbatim: view.name) }
                }
            }
            if !model.views.isEmpty { Divider() }
            Button("Save current view…") { edit(nil) }
            if let active = model.activeSavedView {
                if !active.preferences.matches(model.preferences) {
                    Button("Update saved view") { model.updateView(active) }
                }
                Button("Rename view…") { edit(active) }
                Button("Delete view", role: .destructive) { model.deleteView(active) }
            }
        } label: {
            Image(systemName: model.activeSavedView == nil ? "bookmark" : "bookmark.fill")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(model.activeSavedView?.name ?? String(localized: "Saved pull request views"))
        .accessibilityLabel("Saved pull request views")
        .accessibilityIdentifier("pr-saved-views")
        .sheet(item: $editor) { request in
            VStack(alignment: .leading, spacing: 10) {
                Text(request.view == nil ? "Save current view…" : "Rename view…").t3Font(.headline)
                TextField("Name", text: $name).textFieldStyle(T3TextFieldStyle())
                    .onChange(of: name) { _, _ in invalidName = false }
                if invalidName { Text("Choose a unique name from 1 to 80 characters.").foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { editor = nil }
                    Button("Save") {
                        if model.saveView(named: name, renaming: request.view?.id) { editor = nil }
                        else { invalidName = true }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 350)
        }
    }

    private func edit(_ view: PullRequestSavedView?) {
        name = view?.name ?? (model.preferences.involvement == .reviewing
                              ? String(localized: "PRs Requesting My Review") : "")
        invalidName = false
        editor = .init(view: view)
    }
}

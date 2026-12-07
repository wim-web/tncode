import SwiftUI

struct PullRequestListPageView: View {
    private struct Discovery: Hashable {
        let revision: Int
        let refreshID: Int
        let sources: [PullRequestProjectSource]
    }

    private struct DetailIdentity: Hashable {
        let reference: GitHubPullRequestReference
        let directory: String
    }

    @ObservedObject var workspace: WorkspaceModel
    let openingScope: ThreadGitHubScope?
    let leadingInset: CGFloat
    let closePullRequest: PullRequestListCloseOperation?
    @StateObject private var model: PullRequestListModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.openURL) private var openURL
    @Environment(\.openWorkspaceContentLink) private var openWorkspaceContentLink
    @AppStorage(DiffPreferences.pullRequestLinksOpenInApp) private var openLinksInApp = true
    @FocusState private var searchFocused: Bool
    @FocusState private var focusedPR: GitHubPullRequestReference?
    @State private var hoveredPR: GitHubPullRequestReference?
    @State private var rowIntentTask: Task<Void, Never>?
    @State private var refreshID = 0
    @State private var closeSelection: PullRequestListCloseSelection?

    init(workspace: WorkspaceModel, openingScope: ThreadGitHubScope?, leadingInset: CGFloat,
         closePullRequest: PullRequestListCloseOperation? = nil) {
        self.workspace = workspace
        self.openingScope = openingScope
        self.leadingInset = leadingInset
        self.closePullRequest = closePullRequest
        _model = StateObject(wrappedValue: PullRequestListModel { directory in
            if let scope = openingScope, scope.directory == directory { return workspace.gitHubReader(in: scope) }
            return GitHubReader(directory: directory)
        })
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let discovery = Discovery(revision: workspace.repositoryRevision, refreshID: refreshID, sources: projects)
        let request = model.request
        VStack(spacing: 0) {
            header(palette)
            GeometryReader { geometry in
                let split = model.selected != nil && !model.detailsMaximized && geometry.size.width >= 660
                HStack(spacing: 0) {
                    if model.selected == nil || split {
                        listing
                            .frame(width: split ? min(385, geometry.size.width * 0.47) : nil)
                    }
                    if let tab = model.selected {
                        if split { Divider() }
                        detail(tab)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    WindowKeyMonitor { event, window in
                        guard !workspace.showingCommandPalette, !workspace.showingSettings,
                              window.attachedSheet == nil, window === NSApp.keyWindow else { return false }
                        if let tab = model.selected {
                            let command = workspace.keybindings.config.command(for: event, in: .init(rightPanelOpen: true))
                            if command == .rightPanelClose {
                                if !event.isARepeat { model.close(tab) }
                                return true
                            }
                            if command == .threadCopyReference {
                                if !event.isARepeat {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(tab.reference.url.absoluteString, forType: .string)
                                }
                                return true
                            }
                        }
                        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                        guard modifiers == .command, event.charactersIgnoringModifiers?.lowercased() == "f" else { return false }
                        if geometry.size.width < 660 { model.hideDetails() }
                        model.detailsMaximized = false
                        searchFocused = true
                        return true
                    }
                    .frame(width: 0, height: 0)
                }
            }
        }
        .background(palette.canvas)
        .accessibilityIdentifier("pull-requests-page")
        .sheet(item: $closeSelection, onDismiss: { model.reload() }) { selection in
            if let closePullRequest {
                PullRequestListCloseView(selection: selection, close: closePullRequest)
            }
        }
        .task(id: discovery) { await model.discover(discovery.sources) }
        .onChange(of: focusedPR) { prefetchRow(hoveredPR ?? focusedPR) }
        .onDisappear { rowIntentTask?.cancel() }
        .task(id: request) {
            if let request, !request.more, !request.query.text.isEmpty {
                try? await Task.sleep(for: .milliseconds(250))
            }
            await model.load(request)
        }
    }

    private var projects: [PullRequestProjectSource] {
        workspace.projects.map { project in
            let directory = if let openingScope, openingScope.canReadRepository, openingScope.projectID == project.id {
                openingScope.directory
            } else {
                project.path
            }
            return PullRequestProjectSource(projectID: project.id, title: project.displayTitle, directory: directory)
        }
    }

    private func header(_ palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.header")
        return HStack(spacing: 8) {
            Text("Pull requests")
                .t3Font(size: 14, weight: .medium)
                .foregroundStyle(palette.foreground)
                .accessibilityAddTraits(.isHeader)
            if !model.tabs.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        ForEach(model.tabs) { tab in tabButton(tab) }
                    }
                }
                .scrollIndicators(.hidden)
            } else {
                Spacer(minLength: 0)
            }
            if model.selected != nil {
                iconButton(model.detailsMaximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                           model.detailsMaximized ? "Restore pull request panel" : "Maximize pull request panel") {
                    model.detailsMaximized.toggle()
                }
                iconButton("sidebar.right", "Hide pull request panel", action: model.hideDetails)
            }
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, 20)
        .frame(height: WorkspaceLayout.headerHeight)
        .background { WindowDragArea() }
    }

    private func tabButton(_ tab: PullRequestListModel.Tab) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.tabButton")
        let reference = tab.reference
        let current = tab == model.selected
        return HStack(spacing: 4) {
            Button { model.select(tab) } label: {
                Text(verbatim: "\(reference.repository.slug)#\(reference.number)")
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(current ? .isSelected : [])
            Button { model.close(tab) } label: { Image(systemName: "xmark").imageScale(.small) }
                .buttonStyle(.plain)
                .accessibilityLabel("Close pull request")
        }
        .t3Font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(current ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contextMenu {
            referenceActions(reference)
            Divider()
            Button("Close") { model.close(tab) }
            Button("Close Others") { model.closeOthers(tab) }
            Button("Close to the Right") { model.closeToRight(of: tab) }
            Button("Close All", action: model.closeAll)
        }
    }

    private var listing: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.listing")
        return VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TextField("Search pull requests", text: Binding(
                        get: { model.preferences.text }, set: { text in model.update { $0.text = text } }
                    ))
                    .textFieldStyle(T3TextFieldStyle())
                    .focused($searchFocused)
                    .onSubmit {
                        if let ref = GitHubPullRequestReference(url: model.preferences.text), model.show(ref) { return }
                        model.reload()
                    }
                    .accessibilityIdentifier("pr-search")
                    if !model.preferences.text.isEmpty {
                        iconButton("xmark.circle.fill", "Clear search") { model.update { $0.text = "" } }
                            .accessibilityIdentifier("pr-search-clear")
                    }
                    iconButton("arrow.clockwise", "Refresh pull requests") { refreshID += 1 }
                        .accessibilityIdentifier("pr-refresh")
                }
                HStack(spacing: 6) {
                    T3Select("Involvement", selection: Binding(
                        get: { model.preferences.involvement },
                        set: { value in model.update { $0.involvement = value } }
                    ), options: PullRequestInvolvement.allCases.map { ($0, $0.title) }, width: nil, verbatim: true)
                    T3Select("State", selection: Binding(
                        get: { (try? PullRequestListQuery(model.preferences))?.state ?? model.preferences.state },
                        set: { value in model.update(removing: ["state"]) { $0.state = value } }
                    ), options: GitHubBrowseKind.pullRequests.filters.map { ($0, $0.title) }, width: nil, verbatim: true)
                    .accessibilityIdentifier("pr-filter")
                    Spacer(minLength: 0)
                    PullRequestListFiltersView(model: model)
                    PullRequestSavedViewsMenu(model: model)
                    if closePullRequest != nil {
                        iconButton("checklist", "Select pull requests to close") { prepareClose() }
                            .disabled(!model.entries.contains { closeTarget($0) != nil })
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            if model.discovering || model.request?.more == false {
                ProgressView("Loading pull requests…")
                    .accessibilityIdentifier("pr-list-loading")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                rows
            }
        }
    }

    private var rows: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.rows")
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(model.groups) { group in
                    if model.preferences.involvement == .all {
                        Text("\(group.id.title) · \(group.entries.count)")
                            .t3Font(.caption, weight: .semibold)
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.top, 6)
                    }
                    ForEach(group.entries) { entry in row(entry) }
                }
                if let error = model.loadError ?? model.pageErrors.first {
                    Text(error).foregroundStyle(.secondary).accessibilityIdentifier("pr-list-error")
                    Button("Retry") { refreshID += 1 }.accessibilityIdentifier("pr-list-retry")
                } else if model.entries.isEmpty {
                    Text(emptyText)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("pr-list-empty")
                }
                if model.request?.more == true {
                    ProgressView("Loading more pull requests…").controlSize(.small)
                } else if model.canLoadMore {
                    Button("Load more pull requests", action: model.loadMore)
                        .accessibilityIdentifier("pr-load-more")
                }
            }
            .t3Font(.callout)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var emptyText: String {
        if model.repositories.isEmpty { return String(localized: "No projects with a GitHub repository") }
        return String(localized: "No matching pull requests")
    }

    private func detail(_ tab: PullRequestListModel.Tab) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.detail")
        return PullRequestDetailsView(reader: model.reader(for: tab.source), reference: tab.reference, context: .page,
                               panel: workspace.pullRequestPanels.session(for: tab.reference, project: tab.source.project.projectID,
                                                                         thread: nil),
                               onBack: model.hideDetails, onClose: { model.close(tab) })
            .id(DetailIdentity(reference: tab.reference, directory: tab.source.project.directory))
            .environment(\.openWorkspaceContentLink) { url in
                guard openLinksInApp, !WorkspaceView.requestsExternalLink(NSApp.currentEvent),
                      let link = PullRequestPanelLink(url), link.destination != .web else {
                    openWorkspaceContentLink(url)
                    return
                }
                if model.show(link.reference, borrowing: tab.source), let selected = model.selected {
                    workspace.pullRequestPanels.session(for: link.reference, project: selected.source.project.projectID,
                                                        thread: nil).open(link)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func prefetchRow(_ reference: GitHubPullRequestReference?) {
        rowIntentTask?.cancel()
        guard let reference, model.selected?.reference != reference else { return }
        rowIntentTask = Task {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let source = model.scopedSources.first(where: { $0.repository == reference.repository }),
                  model.entries.contains(where: { $0.reference == reference }) else { return }
            let session = workspace.pullRequestPanels.session(for: reference, project: source.project.projectID, thread: nil)
            _ = try? await session.read(reference, in: model.reader(for: source))
        }
    }

    private func row(_ entry: PullRequestListEntry) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.row")
        let selected = model.selected?.reference == entry.reference
        let node = entry.details
        return Button { model.show(entry.reference) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    stateGlyph(node)
                    Text(verbatim: "#\(node.number)").foregroundStyle(.secondary)
                    Text(verbatim: node.title).t3Font(.callout, weight: .medium).lineLimit(1)
                    Spacer(minLength: 0)
                    status(node)
                }
                HStack(spacing: 6) {
                    Text(verbatim: entry.reference.repository.slug)
                    if let login = node.author?.login { Text(verbatim: "@\(login)") }
                    Text(verbatim: "\(node.headRefName) → \(node.baseRefName)")
                    Spacer(minLength: 0)
                    if let updated = try? Date(node.updatedAt, strategy: .iso8601) { Text(updated, style: .relative) }
                }
                .lineLimit(1)
                .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Text(verbatim: "+\(node.additions)").foregroundStyle(.green)
                    Text(verbatim: "−\(node.deletions)").foregroundStyle(.red)
                    Text(verbatim: node.labelNames.joined(separator: ", ")).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .t3Font(.caption)
            .padding(7)
            .background(selected ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focusedPR, equals: entry.reference)
        .onHover { over in
            if over { hoveredPR = entry.reference }
            else if hoveredPR == entry.reference { hoveredPR = nil }
            else { return }
            prefetchRow(hoveredPR ?? focusedPR)
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("pr-row-\(entry.reference.repository.slug)-\(node.number)")
        .contextMenu {
            referenceActions(entry.reference)
            if closePullRequest != nil, let target = closeTarget(entry) {
                Divider()
                Button("Close pull request on GitHub", role: .destructive) {
                    closeSelection = .init(targets: [target], preselected: [target.id])
                }
            }
        }
    }

    private func closeTarget(_ entry: PullRequestListEntry) -> PullRequestListCloseTarget? {
        guard entry.details.state == "OPEN", entry.details.viewerCanClose == true, let headOID = entry.details.headRefOid,
              !headOID.isEmpty, let source = model.scopedSources.first(where: { $0.repository == entry.reference.repository }) else {
            return nil
        }
        return .init(reference: entry.reference, title: entry.details.title, headOID: headOID, reader: model.reader(for: source))
    }

    private func prepareClose() {
        let targets = model.groups.flatMap(\.entries).compactMap(closeTarget)
        if !targets.isEmpty { closeSelection = .init(targets: targets, preselected: []) }
    }

    private func stateGlyph(_ node: GitHubPullRequestListNode) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.stateGlyph")
        let appearance: (LucideGlyph, Color)
        switch node.state {
        case "MERGED": appearance = (.gitMerge, .purple)
        case "CLOSED": appearance = (.gitPullRequestClosed, .red)
        default: appearance = node.isDraft ? (.gitPullRequestDraft, .secondary) : (.gitPullRequestArrow, .green)
        }
        let state = GitHubItemState.label(node.state, isDraft: node.isDraft)
        return LucideIcon(appearance.0, size: 14)
            .foregroundStyle(appearance.1)
            .help(state)
            .accessibilityLabel(state)
    }

    @ViewBuilder
    private func status(_ node: GitHubPullRequestListNode) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.status")
        if node.hasConflict { badge("exclamationmark.triangle", "Merge conflict", color: .orange) }
        if let decision = node.review {
            switch decision {
            case .approved: badge("checkmark", decision.title, color: .green)
            case .changesRequested: badge("xmark", decision.title, color: .red)
            case .required: badge("person.crop.circle.badge.questionmark", decision.title, color: .secondary)
            case .none: EmptyView()
            }
        }
        switch node.checkState {
        case "SUCCESS": badge("checkmark.circle", "Checks passing", color: .green)
        case "ERROR", "FAILURE": badge("xmark.circle", "Checks failing", color: .red)
        case "PENDING", "EXPECTED": badge("clock", "Checks pending", color: .orange)
        default: EmptyView()
        }
    }

    private func badge(_ systemName: String, _ title: String, color: Color) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.badge")
        return Image(systemName: systemName)
            .foregroundStyle(color)
            .help(Text(localized: title))
            .accessibilityLabel(Text(localized: title))
    }

    @ViewBuilder
    private func referenceActions(_ reference: GitHubPullRequestReference) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.referenceActions")
        Button("Copy link") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(reference.url.absoluteString, forType: .string)
        }
        Button("Copy PR number") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("#\(reference.number)", forType: .string)
        }
        Button("Open on GitHub") { openURL(reference.url) }
        Button("Open or check out in a thread") {
            _ = workspace.openPromptLink(reference.threadCheckoutURL)
        }
        .disabled(workspace.blocksLeavingThread)
    }

    private func iconButton(_ systemName: String, _ title: String, action: @escaping () -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListPageView.iconButton")
        return Button(action: action) { Image(systemName: systemName) }
            .buttonStyle(T3SmallButtonStyle())
            .help(Text(localized: title))
            .accessibilityLabel(Text(localized: title))
    }
}

extension GitHubPullRequestReference {
    var threadCheckoutURL: URL {
        // The validated PR URL has only safe GitHub slug characters and a positive number.
        URL(string: "\(ThreadLink.scheme)://new/v1?pr=\(url.absoluteString)") ?? url
    }
}

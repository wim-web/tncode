import SwiftUI

struct PullRequestDetailsView: View {
    enum Context { case page, thread }

    let reader: GitHubReader
    let number: Int
    private let reference: GitHubPullRequestReference?
    private let context: Context
    private let checkout: GitHubRepository?
    private let openInBrowser: (() -> Void)?
    private let onBack: (() -> Void)?
    private let onClose: (() -> Void)?
    var panel: PullRequestPanelSession?

    @Environment(\.pullRequestWorkspace) private var workspace
    @StateObject private var localPanel = PullRequestPanelSession(draft: .init())
    @State private var details: GitHubPullRequestDetails?
    @State private var error: String?
    @State private var refreshID = 0
    @State private var loadedRevision = 0
    @State private var newHead: String?

    init(reader: GitHubReader, repository: GitHubRepository, number: Int, panel: PullRequestPanelSession? = nil) {
        self.reader = reader
        self.number = number
        self.panel = panel
        context = .thread
        reference = .init(repository: repository, number: number)
        checkout = repository
        onBack = nil
        onClose = nil
        openInBrowser = nil
    }

    init(reader: GitHubReader, reference: GitHubPullRequestReference, context: Context = .thread,
         panel: PullRequestPanelSession? = nil,
         onBack: (() -> Void)? = nil, onClose: (() -> Void)? = nil,
         openInBrowser: (() -> Void)? = nil) {
        self.reader = reader
        number = reference.number
        self.panel = panel
        self.reference = reference
        self.context = context
        checkout = nil
        self.onBack = onBack
        self.onClose = onClose
        self.openInBrowser = openInBrowser
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailsView.body")
        let session = panel ?? workspace.flatMap { model in
            reference.flatMap { ref in model.gitHubScope.map { model.pullRequestPanels.session(for: ref, in: $0) } }
        } ?? localPanel
        let display = details ?? (checkout == nil ? reference.flatMap { session.cachedDetails($0, in: reader) } : nil)
        return VStack(spacing: 0) {
            if let error {
                VStack(spacing: 6) {
                    Text(verbatim: error).textSelection(.enabled).accessibilityIdentifier("pr-detail-error")
                    HStack {
                        Button("Retry", action: refresh).accessibilityIdentifier("pr-detail-retry")
                        if let openInBrowser {
                            Button("Open in Browser Panel", action: openInBrowser)
                                .accessibilityIdentifier("pr-detail-open-browser")
                        }
                    }
                }
                .padding(10)
            }
            if let details = display {
                if let newHead, newHead != details.headOID {
                    HStack {
                        Text("New commits are available. You are reviewing \(String(details.headOID.prefix(8))).")
                        Button("Load new commits", action: refresh)
                    }
                    .t3Font(.callout).padding(8)
                }
                PullRequestDetailContent(reader: reader, details: details, context: context, workspace: workspace, session: session,
                                         draft: session.draft, activity: session.activity,
                                         revision: loadedRevision, refresh: refresh, onBack: onBack, onClose: onClose)
                    .task(id: loadedRevision) {
                        async let discussion: Void = session.activity.prefetch(reader: reader, details: details)
                        if session.tab != .code {
                            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                            if session.tab != .code { await session.code.prefetch(reader: reader, details: details) }
                        }
                        await discussion
                    }
                    .task(id: details.headOID) {
                        while !Task.isCancelled {
                            do { try await Task.sleep(for: .seconds(60)) } catch { return }
                            guard let head = try? await reader.fileRevision(for: details.reference).head.sha,
                                  !Task.isCancelled else { continue }
                            newHead = head
                        }
                    }
            } else if error == nil {
                ProgressView("Loading #\(number)…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { session.presented() }
        .onDisappear { session.dismissed() }
        .task(id: refreshID) {
            do {
                guard let reference else { throw GitHubReader.ReadError.invalidResponse(.pullRequests) }
                let updated: GitHubPullRequestDetails
                if let checkout {
                    updated = try await reader.pullRequestDetails(for: number, in: checkout)
                    try Task.checkCancellation()
                    if refreshID > 0 { session.invalidateTabs() }
                } else {
                    updated = try await session.read(reference, in: reader, refresh: refreshID > 0)
                }
                guard !Task.isCancelled else { return }
                details = updated
                loadedRevision = refreshID
                newHead = nil
                error = nil
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
    }

    private func refresh() { refreshID += 1 }
}

private struct PullRequestDetailContent: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let context: PullRequestDetailsView.Context
    let workspace: WorkspaceModel?
    @ObservedObject var session: PullRequestPanelSession
    @ObservedObject var draft: PullRequestReviewDraft
    @ObservedObject var activity: PullRequestActivitySession
    let revision: Int
    let refresh: () -> Void
    var onBack: (() -> Void)? = nil
    var onClose: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    @Environment(\.openURL) private var openURL
    @Environment(\.openWorkspaceContentLink) private var openLink
    @State private var metadataRead: (PanelRead, Result<GitHubPullRequestMetadata, Error>)?
    @State private var metadataRetry = 0
    @State private var descriptionExpanded = true
    @State private var checksExpanded = false
    @State private var checksPresented = false
    @State private var checksRevision = 0
    @State private var workflowsRequested = false
    @State private var workflowRetry = 0
    @State private var workflowsRead: (PanelRead, Result<GitHubPullRequestWorkflowRuns, Error>)?
    @State private var condensedTabs: Set<PullRequestDetailTab> = []
    @State private var foldHeight: CGFloat = 100
    @State private var hoveredTab: PullRequestDetailTab?
    @FocusState private var focusedTab: PullRequestDetailTab?

    @State private var stackMembership = PullRequestStackMembership.checking
    @State private var lifecycle: GitHubPullRequestLifecycle?
    @State private var canStartThread = false
    @State private var composerPresented = false
    @State private var reviewing = false

    private var tabs: [PullRequestDetailTab] {
        PullRequestDetailTab.allCases.filter { $0 != .guide || workspace?.pullRequestGuideSettings.isEnabled == true }
    }

    private var currentLifecycle: GitHubPullRequestLifecycle? {
        guard let lifecycle, lifecycle.matches(details) else { return nil }
        return lifecycle
    }

    private var reviewTarget: GitHubPullRequestActivityTarget? {
        activity.activity(for: details)?.target
    }

    private struct PanelRead: Equatable {
        let reference: GitHubPullRequestReference
        let directory: String
        let head: String
        let revision: Int
        let retry: Int
    }

    private var metadataRequest: PanelRead {
        .init(reference: details.reference, directory: reader.directory, head: details.headOID,
              revision: revision, retry: metadataRetry)
    }

    private var workflowRequest: PanelRead? {
        guard workflowsRequested else { return nil }
        return .init(reference: details.reference, directory: reader.directory, head: details.headOID,
                     revision: revision, retry: workflowRetry)
    }

    private var workflowResult: Result<GitHubPullRequestWorkflowRuns, Error>? {
        guard let (request, result) = workflowsRead, request == workflowRequest else { return nil }
        return result
    }

    private var metadataResult: Result<GitHubPullRequestMetadata, Error>? {
        guard let (request, result) = metadataRead, request == metadataRequest else { return nil }
        return result
    }

    private var metadata: GitHubPullRequestMetadata? { try? metadataResult?.get() }
    private var metadataError: String? {
        if case .failure(let error) = metadataResult { return error.localizedDescription }
        return nil
    }
    private var palette: T3Palette { T3Palette(colorScheme, themes) }
    private var condensed: Bool { condensedTabs.contains(session.tab) }
    private var pullRequestTitle: String { metadata?.title ?? details.pullRequest.title }
    private var stateTone: Color {
        switch details.pullRequest.state {
        case "MERGED": Color(hex: palette.isDark ? 0xC084FC : 0x7C3AED)
        case "CLOSED": palette.destructiveForeground
        default: details.pullRequest.isDraft ? palette.mutedForeground : palette.success
        }
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.body")
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 0) {
                header(width: geometry.size.width)
                if let error = draft.storageError {
                    Text(verbatim: error).t3Font(size: 12).foregroundStyle(palette.destructiveForeground).padding(8)
                }
                scrollTrackedTabContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .overlay(alignment: .bottomTrailing) {
                composerControl
                    .padding(.trailing, 16)
                    .padding(.bottom, 12)
            }
        }
        .foregroundStyle(palette.foreground)
        .background(palette.canvas)
        .task(id: metadataRequest) {
            let request = metadataRequest
            let result: Result<GitHubPullRequestMetadata, Error>
            do {
                result = .success(try await reader.pullRequestMetadata(for: request.reference))
            } catch {
                result = .failure(error)
            }
            if !Task.isCancelled { metadataRead = (request, result) }
        }
        .task(id: workflowRequest) {
            guard let request = workflowRequest else { return }
            let result: Result<GitHubPullRequestWorkflowRuns, Error>
            do {
                result = .success(try await reader.workflowRuns(in: details))
            } catch {
                result = .failure(error)
            }
            if !Task.isCancelled { workflowsRead = (request, result) }
        }
        .onChange(of: checksExpanded) { _, expanded in
            if expanded { workflowsRequested = true }
        }
        .onChange(of: checksPresented) { _, presented in
            if presented { workflowsRequested = true }
        }
        .onChange(of: details.reference) {
            workflowsRequested = false
            condensedTabs.removeAll()
            descriptionExpanded = true
            checksExpanded = false
            checksPresented = false
        }
        .onChange(of: focusedTab) { _, tab in
            if let tab { Task { await prepare(tab) } }
        }
        .task(id: hoveredTab) {
            guard let tab = hoveredTab else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            await prepare(tab)
        }
        .onChange(of: session.tab) { checksPresented = false }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .environment(\.pullRequestPanelActions, actions)
        .background {
            WindowKeyMonitor { event, window in
                guard let workspace, window === NSApp.keyWindow, window.attachedSheet == nil,
                      !workspace.showingSettings, !workspace.showingCommandPalette,
                      workspace.keybindings.config.command(for: event, in: .init(terminalFocus: ThreadTerminal.hasFocus(in: window)))
                        == .pullRequestCopyNumber else { return false }
                if !event.isARepeat {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("#\(details.reference.number)", forType: .string)
                }
                return true
            }.frame(width: 0, height: 0)
        }
        .onChange(of: tabs, initial: true) { _, available in
            if !available.contains(session.tab) { session.tab = .summary }
        }
    }

    @ViewBuilder
    private func headerControls(width: CGFloat) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.headerControls")
        if let workspace {
            PullRequestThreadActionsView(actions: .init(
                model: workspace, details: details, currentThread: workspace.draftProjectScope,
                hasConflicts: currentLifecycle?.pullRequest.hasConflicts == true, findings: activity.findings(for: details.headOID),
                projectsChanged: { canStartThread = !$0.isEmpty }
            )) { actions in
                headerRow(width: width) {
                    if context == .page { actions.checkoutMenu(compact: width < 560) }
                } overflowItems: {
                    actions.overflowItems(includesCheckout: context == .thread)
                }
            }
        } else {
            headerRow(width: width) { EmptyView() } overflowItems: { EmptyView() }
        }
    }

    private func headerRow<CheckoutControl: View, OverflowItems: View>(
        width: CGFloat, @ViewBuilder checkoutControl: () -> CheckoutControl, @ViewBuilder overflowItems: () -> OverflowItems
    ) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.headerRow")
        return HStack(spacing: 4) {
            crumbs
            Spacer(minLength: 4)
            PullRequestStackView(reader: reader, details: details, refresh: refresh,
                                 membership: $stackMembership, refreshRevision: revision,
                                 compact: width < 480)
            PullRequestLifecycleView(reader: reader, details: details,
                                     stackMembership: stackMembership,
                                     refreshRevision: revision, compact: width < 480, refresh: refresh,
                                     lifecycleChanged: { lifecycle = $0 },
                                     checkoutControl: checkoutControl, overflowItems: overflowItems)
            if let onClose {
                Button(action: onClose) { LucideIcon(.panelRight, size: 14) }
                    .buttonStyle(T3IconButtonStyle(size: 24))
                    .help("Collapse pull request panel")
                    .accessibilityLabel("Collapse pull request panel")
            }
        }
        .frame(minHeight: 28)
    }

    private func header(width: CGFloat) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.header")
        return VStack(alignment: .leading, spacing: 0) {
            headerControls(width: width)
                .padding(.horizontal, 16)

            if condensed {
                HStack(spacing: 8) {
                    attribution(compact: true)
                    Rectangle().fill(palette.border).frame(width: 1, height: 12)
                    branches(compact: true)
                    stats(compact: true)
                }
                .frame(minHeight: 20)
                .padding(.horizontal, 16)
                .padding(.top, 4).padding(.bottom, 8)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    PullRequestOverviewTitle(reader: reader, details: details, refresh: refresh, metadata: metadata)
                        .frame(minHeight: 24)
                    HStack(spacing: 8) {
                        attribution(compact: false)
                        Spacer(minLength: 4)
                        Button { copy(details.checkoutCommand) } label: {
                            Text(verbatim: details.checkoutCommand)
                                .t3Font(size: 12, design: .monospaced)
                                .lineLimit(1)
                                .frame(maxWidth: width < 480 ? width * 0.30 : nil, alignment: .trailing)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(palette.mutedForeground)
                        .accessibilityLabel("Copy checkout command")
                        .help("Copy checkout command")
                    }
                    .frame(minHeight: 20)
                    .padding(.top, 8)

                    HStack(spacing: 8) {
                        branches(compact: false)
                        stats(compact: false)
                    }
                    .frame(minHeight: 20)
                    .padding(.top, 16)
                }
                .padding(.top, 4)
                .padding(.bottom, 16)
                .padding(.horizontal, 16)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { foldHeight = $0 }
            }
            rule
            tabBar(width: width)
            rule
        }
    }

    private var crumbs: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.crumbs")
        return HStack(spacing: 4) {
            if let onBack {
                Button(action: onBack) { LucideIcon(.arrowLeft, size: 14) }
                    .buttonStyle(T3IconButtonStyle(size: 20))
                    .padding(.leading, -6)
                    .help("Back to pull requests")
                    .accessibilityLabel("Back to pull requests")
            }
            if !condensed {
                Button {
                    openLink(details.url.deletingLastPathComponent().deletingLastPathComponent())
                } label: {
                    Text(verbatim: details.reference.repository.slug)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .buttonStyle(.plain)
                .help(details.reference.repository.slug)
            }
            Button {
                openURL(details.url)
            } label: {
                HStack(spacing: 3) {
                    Text(verbatim: "#\(details.reference.number)")
                    LucideIcon(.externalLink, size: 10)
                }
                .foregroundStyle(stateTone)
                .fixedSize()
            }
            .buttonStyle(.plain)
            .help(details.pullRequest.stateLabel)
            .accessibilityLabel("Open on GitHub")
            .accessibilityValue(details.pullRequest.stateLabel)
            .accessibilityIdentifier("pr-open")
            .contextMenu {
                Button("Copy link") { copy(details.url.absoluteString) }
                Button("Copy PR number") { copy("#\(details.reference.number)") }
                Button("Open on GitHub") { openURL(details.url) }
            }
            if condensed {
                Text(verbatim: pullRequestTitle)
                    .lineLimit(1)
                    .foregroundStyle(palette.foreground)
                    .help(pullRequestTitle)
            }
        }
        .t3Font(size: 12, weight: .medium)
        .foregroundStyle(palette.mutedForeground)
    }

    private func attribution(compact: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.attribution")
        return HStack(spacing: 6) {
            if let author = metadata?.author ?? details.pullRequest.author?.login, !author.isEmpty {
                PullRequestAvatar(login: author).help(author)
                if !compact {
                    Text(verbatim: author).t3Font(size: 12, weight: .medium)
                        .foregroundStyle(palette.foreground)
                        .lineLimit(1)
                }
            }
            if let date = details.updatedAt ?? metadata?.createdAt ?? details.createdAt {
                if !compact { Text(verbatim: "·").opacity(0.5) }
                let relative = date.formatted(.relative(presentation: .numeric, unitsStyle: .narrow))
                Group {
                    if compact || details.updatedAt == nil {
                        Text(verbatim: relative)
                    } else {
                        Text("updated \(relative)")
                    }
                }
                .lineLimit(1)
                .help(date.formatted(date: .long, time: .shortened))
                .layoutPriority(1)
            }
        }
        .t3Font(size: compact ? 10 : 12)
        .foregroundStyle(palette.mutedForeground)
        .layoutPriority(compact ? -1 : 0)
    }

    private func branches(compact: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.branches")
        return HStack(spacing: 6) {
            let base = metadata?.baseRef ?? details.baseRef
            Text(verbatim: base)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(base)
                .accessibilityIdentifier("pr-base-branch")
            if !compact, let metadata, metadata.canChangeBase {
                PullRequestMetadataPickerButton(reader: reader, details: details, kind: .base, metadata: metadata,
                                                label: "Edit base branch", refresh: refresh)
            }
            LucideIcon(.arrowLeft, size: compact ? 12 : 14)
                .opacity(0.6)
                .accessibilityLabel("Receives changes from")
            Button { copy(details.headRef) } label: {
                Text(verbatim: details.headRef).lineLimit(1).truncationMode(.middle)
            }
            .buttonStyle(.plain)
            .help(details.headRef)
            .contextMenu {
                Button("Copy branch name") { copy(details.headRef) }
                Button("Copy checkout command") { copy(details.checkoutCommand) }
            }
            Spacer(minLength: 0)
        }
        .t3Font(size: compact ? 10 : 12, design: .monospaced)
        .foregroundStyle(palette.mutedForeground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pull request branches")
    }

    @ViewBuilder private func stats(compact: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.stats")
        if let count = metadata?.changedFiles ?? details.changedFiles {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    LucideIcon(.fileDiff, size: compact ? 12 : 14)
                    if compact {
                        Text(count.formatted())
                    } else if count == 1 {
                        Text("1 file")
                    } else {
                        Text("\(count) files")
                    }
                }
                .accessibilityLabel("Files changed (\(count))")
                if let metadata, metadata.additions != 0 || metadata.deletions != 0 {
                    HStack(spacing: 4) {
                        Text(verbatim: "+\(metadata.additions.formatted())").foregroundStyle(palette.success)
                        Text(verbatim: "−\(metadata.deletions.formatted())").foregroundStyle(palette.destructiveForeground)
                    }
                    .t3Font(size: compact ? 10 : 12, design: .monospaced)
                }
            }
            .t3Font(size: compact ? 10 : 12)
            .monospacedDigit()
            .foregroundStyle(palette.mutedForeground)
            .fixedSize()
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("pr-diff-stats")
        }
    }

    private var rule: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.rule")
        return Rectangle().fill(palette.border.opacity(0.6)).frame(height: 1).accessibilityHidden(true)
    }

    private func tabBar(width: CGFloat) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.tabBar")
        let tight = width < 380 && tabs.count > 3
        let segments = HStack(spacing: 2) {
            ForEach(tabs, id: \.self) { tab in
                let selected = session.tab == tab
                Button { session.tab = tab } label: {
                    Text(verbatim: tab.title)
                        .t3Font(size: tight ? 12 : 14, weight: .medium)
                        .lineLimit(1)
                        .padding(.horizontal, tight ? 7 : 12)
                        .frame(minHeight: 24)
                        .foregroundStyle(selected ? palette.foreground : palette.mutedForeground)
                        .background(selected ? palette.segmentedSelected : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .shadow(color: .black.opacity(selected && !palette.isDark ? 0.08 : 0), radius: 1, y: 1)
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .focusable()
                .focused($focusedTab, equals: tab)
                .focusVisibleRing()
                .onHover { hovering in
                    if hovering { hoveredTab = tab }
                    else if hoveredTab == tab { hoveredTab = nil }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("pr-tab-\(tab.rawValue)")
            }
        }
        .padding(2)
        .background(palette.input.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .layoutPriority(1)
        return Group {
            if session.tab == .timeline {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        segments.fixedSize()
                        Spacer(minLength: 0)
                        timelineTools.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        segments
                        HStack { Spacer(); timelineTools }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    segments
                    Spacer(minLength: 0)
                    if session.tab == .summary {
                        PullRequestChecksStatus(details: details, isPresented: $checksPresented,
                                                compact: width < (tabs.count > 3 ? 440 : 385), workflowResult: workflowResult) {
                            checksExpanded = true
                            checksRevision += 1
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var timelineTools: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.timelineTools")
        let known = activity.activity(for: details) != nil
        return HStack(spacing: 8) {
            HStack(spacing: 3) {
                LucideIcon(.messageSquare, size: 12)
                Text(verbatim: known ? activity.counts.comments.formatted() : "…")
            }
            .accessibilityLabel("Comments")
            HStack(spacing: 3) {
                Image(systemName: "point.topleft.down.to.point.bottomright.curvepath").t3GlyphFont(size: 11)
                Text(verbatim: known ? activity.counts.commits.formatted() : "…")
            }
            .accessibilityLabel("Commits")
            PullRequestTimelineOrderButton()
        }
        .foregroundStyle(palette.mutedForeground)
        .t3Font(size: 12)
        .frame(minHeight: 24)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @ViewBuilder private var composerControl: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.composerControl")
        if reviewTarget?.canDiscuss != false {
            reviewButton
        }
    }

    private var reviewButton: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.reviewButton")
        return Button {
            if !composerPresented { reviewing = !draft.comments.isEmpty }
            composerPresented.toggle()
        } label: {
            LucideIcon(.messageSquare, size: 16)
                .foregroundStyle(palette.foreground)
                .frame(width: 32, height: 32)
                .background(palette.popover, in: Circle())
                .overlay { Circle().strokeBorder(palette.border.opacity(0.6)) }
                .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
                .overlay(alignment: .topTrailing) {
                    if !draft.comments.isEmpty {
                        Text(draft.comments.count.formatted())
                            .t3Font(size: 9, weight: .semibold)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 14, minHeight: 14)
                            .foregroundStyle(.white)
                            .background(palette.info, in: Capsule())
                    }
                }
        }
        .buttonStyle(.plain)
        .help("Comment or review")
        .accessibilityLabel("Comment or review")
        .accessibilityIdentifier("pr-open-review")
        .t3Popup(isPresented: $composerPresented, placement: .init(side: .top, align: .end, sideOffset: 8),
                 dismissDisabled: activity.busy) {
            PullRequestPanelComposer(reader: reader, details: details, session: activity, draft: draft,
                                     lifecycle: currentLifecycle, reviewing: $reviewing,
                                     dismiss: { composerPresented = false }, refresh: refresh)
        }
    }

    private var scrollTrackedTabContent: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.scrollTrackedTabContent")
        let tab = session.tab
        return tabContent.onPreferenceChange(PullRequestScrollOffset.self) { offset in
            guard let offset else { return }
            if condensedTabs.contains(tab) {
                if offset < 4 { condensedTabs.remove(tab) }
            } else if offset > foldHeight + 32 {
                condensedTabs.insert(tab)
            }
        }
    }

    @ViewBuilder private var tabContent: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestDetailContent.tabContent")
        switch session.tab {
        case .summary:
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        PullRequestOverviewView(reader: reader, details: details, refresh: refresh, metadata: metadata,
                                                error: metadataError, retry: { metadataRetry += 1 },
                                                descriptionExpanded: $descriptionExpanded)
                        PullRequestSummarySection("Checks", id: "pr-checks-section", isExpanded: $checksExpanded) {
                            PullRequestChecksView(reader: reader, details: details, refresh: refresh,
                                                  canRerun: currentLifecycle?.repository.canWrite == true,
                                                  workflowResult: workflowResult, retryWorkflow: { workflowRetry += 1 })
                                .id(revision)
                        }
                        .id("checks")
                        PullRequestActivityView(reader: reader, details: details, mode: .summary,
                                                session: activity, lifecycle: lifecycle, refresh: refresh)
                    }
                    .padding(.horizontal, 16).padding(.bottom, 48)
                    .reportPullRequestScrollOffset()
                }
                .task(id: session.reveal?.id) {
                    if case .url(let link) = session.reveal?.target, link.destination == .checks {
                        checksExpanded = true
                        proxy.scrollTo("checks", anchor: .top)
                    }
                }
                .onChange(of: checksRevision) { proxy.scrollTo("checks", anchor: .top) }
            }
        case .timeline:
            PullRequestActivityView(reader: reader, details: details, mode: .timeline,
                                    revealURL: session.revealURL, revealID: session.reveal?.id,
                                    session: activity, lifecycle: lifecycle, refresh: refresh)
                .id(revision)
        case .guide:
            if let workspace {
                PullRequestGuideView(reader: reader, details: details, model: workspace, refresh: refresh)
            }
        case .code:
            PullRequestCodeView(reader: reader, details: details, refresh: refresh, reviewDraft: draft,
                                reveal: session.codeReveal, selectedCommit: session.commit, codeSession: session.code)
                .id(revision)
        }
    }

    private func prepare(_ tab: PullRequestDetailTab) async {
        switch tab {
        case .timeline: await activity.prefetch(reader: reader, details: details)
        case .code: await session.code.prefetch(reader: reader, details: details)
        case .summary, .guide: break
        }
    }

    private var actions: PullRequestPanelActions {
        var result = PullRequestPanelActions()
        result.openFile = { session.openFile($0, line: $1, side: .right) }
        result.openDiffLine = { session.openFile($0, line: $1, side: $2) }
        result.openDiscussion = { url in
            guard let link = PullRequestPanelLink(url), link.reference == details.reference, link.destination == .timeline else { return }
            session.open(link)
        }
        result.openCommit = session.openCommit
        if reviewTarget?.allows(.comment) != false {
            result.openReview = {
                reviewing = true
                composerPresented = true
            }
        }
        guard let workspace else { return result }
        let scope = workspace.draftProjectScope
        if let scope, workspace.canAddPullRequestContext(to: scope) {
            result.addToChat = { text in
                do { try workspace.addPullRequestContext(text, details: details, to: scope) }
                catch { workspace.toasts.error(String(localized: "Unable to add to chat"), error) }
            }
        }
        if canStartThread {
            result.startThread = { text in
                Task {
                    do { try await workspace.startPullRequestThread(text, details: details, preferring: scope?.projectID, from: scope) }
                    catch {
                        workspace.toasts.add(.error, title: String(localized: "Could not open a thread"),
                                             description: String(localized: "Try again from the project, or open a thread first."))
                    }
                }
            }
        }
        return result
    }
}

private struct PullRequestScrollOffset: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        DiagnosticActivity.shared.count("PullRequestScrollOffset.reduce")
        if let next = nextValue() { value = next }
    }
}

extension View {
    func reportPullRequestScrollOffset() -> some View {
        let _ = DiagnosticActivity.shared.count("View.reportPullRequestScrollOffset")
        return background {
            GeometryReader { content in
                Color.clear.preference(key: PullRequestScrollOffset.self,
                                       value: -content.frame(in: .scrollView(axis: .vertical)).minY)
            }
        }
    }
}

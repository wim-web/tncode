import SwiftUI

struct PullRequestDetailsView: View {
    let reader: GitHubReader
    let number: Int
    private let read: () async throws -> GitHubPullRequestDetails
    private let openInBrowser: (() -> Void)?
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
        openInBrowser = nil
        read = { try await reader.pullRequestDetails(for: number, in: repository) }
    }

    init(reader: GitHubReader, reference: GitHubPullRequestReference, panel: PullRequestPanelSession? = nil,
         openInBrowser: (() -> Void)? = nil) {
        self.reader = reader
        number = reference.number
        self.panel = panel
        self.openInBrowser = openInBrowser
        read = { try await reader.linkedPullRequestDetails(for: reference) }
    }

    var body: some View {
        VStack(spacing: 0) {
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
            if let details {
                if let newHead, newHead != details.headOID {
                    HStack {
                        Text("New commits are available. You are reviewing \(String(details.headOID.prefix(8))).")
                        Button("Load new commits", action: refresh)
                    }
                    .t3Font(.callout).padding(8)
                }
                let session = panel ?? workspace.flatMap { model in
                    model.gitHubScope.map { model.pullRequestPanels.session(for: details.reference, in: $0) }
                } ?? localPanel
                PullRequestDetailContent(reader: reader, details: details, workspace: workspace, session: session,
                                         draft: session.draft, activity: session.activity,
                                         revision: loadedRevision, refresh: refresh)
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
        .task(id: refreshID) {
            do {
                let updated = try await read()
                guard !Task.isCancelled else { return }
                details = updated
                loadedRevision += 1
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
    let workspace: WorkspaceModel?
    @ObservedObject var session: PullRequestPanelSession
    @ObservedObject var draft: PullRequestReviewDraft
    @ObservedObject var activity: PullRequestActivitySession
    let revision: Int
    let refresh: () -> Void

    @State private var allowsStandaloneMerge = false
    @State private var lifecycle: GitHubPullRequestLifecycle?
    @State private var canStartThread = false
    @State private var actionError: String?
    @State private var reviewPresented = false

    private var tabs: [PullRequestDetailTab] {
        PullRequestDetailTab.allCases.filter { $0 != .guide || workspace?.pullRequestGuideSettings.isEnabled == true }
    }

    private var hasConflicts: Bool {
        guard let lifecycle, lifecycle.matches(details) else { return false }
        return lifecycle.pullRequest.hasConflicts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(verbatim: details.reference.repository.slug)
                        .t3Font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button(action: refresh) { Image(systemName: "arrow.clockwise") }
                        .help("Refresh pull request").accessibilityLabel("Refresh pull request")
                    Link(destination: details.url) { Image(systemName: "arrow.up.right.square") }
                        .help("Open on GitHub").accessibilityLabel("Open on GitHub").accessibilityIdentifier("pr-open")
                }
                .buttonStyle(T3SmallButtonStyle(kind: .ghost))
                PullRequestOverviewTitle(reader: reader, details: details, refresh: refresh)
                HStack(alignment: .top) {
                    Text(details.pullRequest.stateLabel)
                        .t3Font(.caption, weight: .semibold)
                        .foregroundStyle(details.pullRequest.state == "MERGED" ? Color.purple : Color.secondary)
                    Spacer(minLength: 4)
                    if let workspace {
                        PullRequestThreadActionsView(model: workspace, details: details, currentThread: workspace.draftProjectScope,
                                                     hasConflicts: hasConflicts, findings: activity.findings(for: details.headOID),
                                                     projectsChanged: { canStartThread = !$0.isEmpty })
                            .buttonStyle(.borderless)
                    }
                }
                PullRequestStackView(reader: reader, details: details, refresh: refresh,
                                     allowsSinglePullRequestMerge: $allowsStandaloneMerge, refreshRevision: revision)
                PullRequestLifecycleView(reader: reader, details: details,
                                         allowsSinglePullRequestMerge: allowsStandaloneMerge, refreshRevision: revision, refresh: refresh,
                                         lifecycleChanged: { lifecycle = $0 })
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            Divider()
            HStack(spacing: 4) {
                ForEach(tabs, id: \.self) { tab in
                    Button { session.tab = tab } label: {
                        Text(verbatim: tab.title)
                            .t3Font(.callout, weight: session.tab == tab ? .semibold : .regular)
                            .padding(.horizontal, 5).padding(.vertical, 4)
                            .background(session.tab == tab ? Color.accentColor.opacity(0.16) : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(session.tab == tab ? .isSelected : [])
                    .accessibilityIdentifier("pr-tab-\(tab.rawValue)")
                }
                Spacer(minLength: 2)
                Button { reviewPresented = true } label: {
                    ViewThatFits(in: .horizontal) {
                        Label("Review", systemImage: "text.bubble").fixedSize()
                        Image(systemName: "text.bubble")
                    }
                }
                .buttonStyle(T3SmallButtonStyle()).accessibilityLabel("Review").accessibilityIdentifier("pr-open-review")
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            Divider()
            if let error = actionError ?? draft.storageError {
                Text(verbatim: error).t3Font(.callout).foregroundStyle(.red).padding(8)
            }
            tabContent
        }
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
        .sheet(isPresented: $reviewPresented) {
            PullRequestReviewComposer(reader: reader, details: details, draft: draft, session: activity, refresh: refresh)
        }
        .onChange(of: tabs, initial: true) { _, available in
            if !available.contains(session.tab) { session.tab = .summary }
        }
    }

    @ViewBuilder private var tabContent: some View {
        switch session.tab {
        case .summary:
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        PullRequestOverviewView(reader: reader, details: details, refresh: refresh)
                        Divider()
                        PullRequestChecksView(reader: reader, details: details, refresh: refresh).id("checks")
                        Divider()
                        PullRequestActivityView(reader: reader, details: details, mode: .summary,
                                                session: activity, lifecycle: lifecycle, refresh: refresh)
                    }
                    .id(revision)
                    .padding(14)
                }
                .task(id: session.reveal?.id) {
                    if case .url(let link) = session.reveal?.target, link.destination == .checks {
                        proxy.scrollTo("checks", anchor: .top)
                    }
                }
            }
        case .timeline:
            PullRequestActivityView(reader: reader, details: details, mode: .timeline,
                                    revealURL: session.revealURL, session: activity, lifecycle: lifecycle, refresh: refresh)
                .id(revision)
        case .guide:
            if let workspace {
                PullRequestGuideView(reader: reader, details: details, model: workspace, refresh: refresh)
            }
        case .code:
            PullRequestCodeView(reader: reader, details: details, refresh: refresh, reviewDraft: draft,
                                reveal: session.codeReveal, selectedCommit: session.commit)
                .id(revision)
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
        result.openReview = { reviewPresented = true }
        guard let workspace else { return result }
        let scope = workspace.draftProjectScope
        if let scope, workspace.canAddPullRequestContext(to: scope) {
            result.addToChat = { text in
                do { try workspace.addPullRequestContext(text, details: details, to: scope) }
                catch { actionError = error.localizedDescription }
            }
        }
        if canStartThread {
            result.startThread = { text in
                Task {
                    do { try await workspace.startPullRequestThread(text, details: details, preferring: scope?.projectID, from: scope) }
                    catch { actionError = error.localizedDescription }
                }
            }
        }
        return result
    }
}

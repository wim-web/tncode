import SwiftUI

@MainActor
struct PullRequestActivityView: View {
    enum Mode { case summary, timeline }

    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let mode: Mode
    let revealURL: URL?
    let lifecycle: GitHubPullRequestLifecycle?
    let refresh: () -> Void

    @Environment(\.pullRequestPanelActions) private var actions
    @AppStorage("pullRequestTimelineNewestFirst") private var newestFirst = false
    @AppStorage("pullRequestFindingsOnly") private var findingsOnly = false
    @AppStorage("pullRequestUnresolvedOnly") private var unresolvedOnly = false
    @AppStorage("pullRequestShowBots") private var showBots = true
    @ObservedObject private var session: PullRequestActivitySession
    @State private var activity: GitHubPullRequestActivity?
    @State private var reading = false
    @State private var readError: String?
    @State private var reload = 0
    @State private var confirmingClose = false

    init(reader: GitHubReader, details: GitHubPullRequestDetails, mode: Mode,
         revealURL: URL? = nil, session: PullRequestActivitySession, lifecycle: GitHubPullRequestLifecycle?,
         refresh: @escaping () -> Void) {
        self.reader = reader
        self.details = details
        self.mode = mode
        self.revealURL = revealURL
        self.lifecycle = lifecycle
        self.refresh = refresh
        self.session = session
    }

    private struct Request: Hashable {
        let reference: GitHubPullRequestReference
        let head: String
        let revision: Int
        let reload: Int
    }

    private var request: Request {
        Request(reference: details.reference, head: details.headOID, revision: session.revision, reload: reload)
    }

    var body: some View {
        Group {
            switch mode {
            case .summary:
                content
            case .timeline:
                ScrollViewReader { proxy in
                    ScrollView { content.padding(18) }
                        .task(id: revealedEntry?.id) {
                            if let entry = revealedEntry {
                                withAnimation { proxy.scrollTo(entry.id, anchor: .center) }
                            }
                        }
                }
            }
        }
        .task(id: request) { await load() }
    }

    private var revealedEntry: GitHubPullRequestActivity.Entry? {
        revealURL.flatMap { activity?.entry(for: $0) }
    }

    private func entries(in activity: GitHubPullRequestActivity, revealing revealed: String?) -> [GitHubPullRequestActivity.Entry] {
        switch mode {
        case .timeline:
            return newestFirst ? Array(activity.entries.reversed()) : activity.entries
        case .summary:
            let filter = GitHubPullRequestActivity.Filter(
                findingsOnly: findingsOnly, unresolvedOnly: unresolvedOnly, showBots: showBots
            )
            return activity.entries.filter { $0.id == revealed || filter.includes($0) }
        }
    }

    private var content: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            HStack {
                if mode == .summary {
                    Text("Discussion").t3Font(.headline)
                } else {
                    Text("Timeline").t3Font(.headline)
                }
                Spacer()
                if mode == .summary {
                    Menu {
                        Toggle("Findings only", isOn: $findingsOnly)
                        Toggle("Unresolved only", isOn: $unresolvedOnly)
                        Toggle("Show bots", isOn: $showBots)
                    } label: {
                        Label("Filter discussion", systemImage: "line.3.horizontal.decrease.circle")
                    }
                } else {
                    Picker("Timeline order", selection: $newestFirst) {
                        Text("Oldest first").tag(false)
                        Text("Newest first").tag(true)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Button {
                    reload += 1
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .disabled(reading)
            }
            if let readError {
                HStack(alignment: .firstTextBaseline) {
                    Text(verbatim: readError).foregroundStyle(.secondary)
                    Button("Refresh pull request", action: refresh)
                }
            }
            if let error = session.error {
                Text(verbatim: error).t3Font(.callout).foregroundStyle(.red)
            }
            if let activity {
                let revealed = revealedEntry?.id
                let entries = entries(in: activity, revealing: revealed)
                if entries.isEmpty {
                    Text("No matching pull request activity.").t3Font(.callout).foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    row(entry, target: activity.target)
                        .id(entry.id)
                        .background {
                            if revealed == entry.id {
                                RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.12))
                            }
                        }
                }
                if activity.target.canDiscuss {
                    newComment(target: activity.target)
                }
                if let openReview = actions.openReview, activity.target.isOpen, activity.target.canDiscuss {
                    Button("Review changes", action: openReview)
                }
            } else if readError == nil {
                ProgressView("Loading pull request activity…")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier(mode == .timeline ? "pr-timeline" : "pr-discussion")
    }

    @ViewBuilder
    private func row(_ entry: GitHubPullRequestActivity.Entry, target: GitHubPullRequestActivityTarget) -> some View {
        switch entry {
        case .comment(let comment):
            commentCard(comment, target: target, allowsHandoff: true)
                .modifier(PullRequestActivityCard())
        case .thread(let thread):
            threadCard(thread, target: target).modifier(PullRequestActivityCard())
        case .commit(_, let commit):
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                    if let openCommit = actions.openCommit {
                        Button { openCommit(commit.oid) } label: {
                            Text(verbatim: commit.messageHeadline).multilineTextAlignment(.leading)
                        }
                        .buttonStyle(.link)
                    } else {
                        Link(destination: details.url.appending(path: "commits/\(commit.oid)")) {
                            Text(verbatim: commit.messageHeadline)
                        }
                    }
                    Text(verbatim: String(commit.oid.prefix(7))).t3Font(.caption, design: .monospaced)
                }
                byline(commit.author?.user.map { "@\($0.login)" } ?? commit.author?.name, date: commit.committedDate)
            }
        case .history(_, let history):
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                    Text(verbatim: history.title).t3Font(.callout, weight: .medium)
                }
                byline(history.actor.map { "@\($0.login)" }, date: history.createdAt)
                if let detail = history.detail {
                    PullRequestMarkdown(text: detail, baseURL: details.url)
                }
            }
        }
    }

    private func threadCard(_ thread: GitHubPullRequestActivity.Thread,
                            target: GitHubPullRequestActivityTarget) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                if let openFile = actions.openFile, !thread.isOutdated {
                    Button { openFile(thread.path, thread.line) } label: {
                        Text(verbatim: thread.location).t3Font(.caption, design: .monospaced)
                            .multilineTextAlignment(.leading)
                    }
                    .buttonStyle(.link)
                } else {
                    Text(verbatim: thread.location).t3Font(.caption, design: .monospaced)
                }
                Spacer()
                if thread.isResolved { Text("Resolved").t3Font(.caption).foregroundStyle(.secondary) }
                if thread.isOutdated { Text("Outdated").t3Font(.caption).foregroundStyle(.secondary) }
                if thread.isResolved ? thread.viewerCanUnresolve : thread.viewerCanResolve {
                    Button {
                        write(.setResolved(threadID: thread.id, resolved: !thread.isResolved), target: target)
                    } label: {
                        if thread.isResolved { Text("Unresolve") } else { Text("Resolve") }
                    }
                    .disabled(session.busy)
                }
            }
            ForEach(thread.comments) { comment in
                if comment.id != thread.root.id { Divider() }
                commentCard(comment, target: target, allowsHandoff: false)
                    .background {
                        if let fragment = revealURL?.fragment, comment.url.fragment == fragment {
                            RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.12))
                        }
                    }
            }
            let discussion = thread.comments.map { $0.body }.joined(separator: "\n\n")
            HStack {
                handoff(discussion, url: thread.root.url, location: thread.location, canFix: !thread.isResolved)
                if thread.viewerCanReply && !session.openReplies.contains(thread.id) {
                    Button("Reply") { session.openReplies.insert(thread.id) }
                }
            }
            if session.openReplies.contains(thread.id), thread.viewerCanReply {
                replyEditor(thread, target: target)
            }
        }
    }

    private func commentCard(_ comment: GitHubPullRequestActivity.Comment,
                             target: GitHubPullRequestActivityTarget, allowsHandoff: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                byline(comment.author.map { "@\($0.login)" }, date: comment.date)
                if let verdict = verdictLabel(comment.state) {
                    Text(verbatim: verdict).t3Font(.caption, weight: .semibold)
                }
                if comment.lastEditedAt != nil {
                    Text("Edited").t3Font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let url = safeCommentLink(comment.url) {
                    Link(destination: url) {
                        Label("Open on GitHub", systemImage: "arrow.up.right.square").labelStyle(.iconOnly)
                    }
                }
                if comment.viewerCanUpdate && session.edits[comment.id] == nil {
                    Button("Edit") { session.edits[comment.id] = comment.body }
                }
            }
            if session.edits[comment.id] != nil, comment.viewerCanUpdate {
                editEditor(comment, target: target)
            } else if comment.isMinimized {
                DisclosureGroup("Minimized comment") {
                    PullRequestMarkdown(text: comment.body, baseURL: details.url,
                                        revision: details.markdownRevision, reader: reader)
                }
            } else if !comment.body.isEmpty {
                PullRequestMarkdown(text: comment.body, baseURL: details.url,
                                    revision: details.markdownRevision, reader: reader)
            }
            reactions(comment, target: target)
            if allowsHandoff && !comment.body.isEmpty {
                HStack {
                    handoff(comment.body, url: comment.url, location: nil, canFix: comment.state != "DISMISSED")
                }
            }
        }
    }

    private func byline(_ author: String?, date: Date) -> some View {
        HStack(spacing: 6) {
            if let author {
                Text(verbatim: author).t3Font(.callout, weight: .semibold)
            } else {
                Text("Unknown author").t3Font(.callout)
            }
            Text(date, format: .dateTime.year().month().day().hour().minute())
                .t3Font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func reactions(_ comment: GitHubPullRequestActivity.Comment,
                           target: GitHubPullRequestActivityTarget) -> some View {
        let groups = (comment.reactionGroups ?? []).filter { $0.reactors.totalCount > 0 }
        if !groups.isEmpty || comment.viewerCanReact {
            ScrollView(.horizontal) {
                HStack(spacing: 5) {
                    ForEach(groups, id: \.content) { group in
                        Button {
                            write(.setReaction(id: comment.id, reaction: group.content, selected: !group.viewerHasReacted),
                                  target: target)
                        } label: {
                            Text(verbatim: "\(group.content.glyph) \(group.reactors.totalCount)")
                        }
                        .tint(group.viewerHasReacted ? .accentColor : nil)
                        .accessibilityLabel(Text(verbatim: group.content.label))
                        .accessibilityValue(Text(verbatim: String(group.reactors.totalCount)))
                        .accessibilityAddTraits(group.viewerHasReacted ? .isSelected : [])
                        .disabled(session.busy || !comment.viewerCanReact)
                    }
                    if comment.viewerCanReact {
                        Menu {
                            ForEach(GitHubPullRequestActivity.Reaction.allCases) { reaction in
                                let selected = groups.contains { $0.content == reaction && $0.viewerHasReacted }
                                Button {
                                    write(.setReaction(id: comment.id, reaction: reaction, selected: !selected), target: target)
                                } label: {
                                    Text(verbatim: "\(reaction.glyph) \(reaction.label)")
                                }
                            }
                        } label: {
                            Label("Add reaction", systemImage: "face.smiling").labelStyle(.iconOnly)
                        }
                        .fixedSize()
                        .disabled(session.busy)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    @ViewBuilder
    private func handoff(_ text: String, url: URL, location: String?, canFix: Bool) -> some View {
        if let add = actions.addToChat {
            Button("Add to chat") { add(context(text, url: url, location: location)) }
        }
        if canFix, let fix = actions.startThread {
            Button("Fix in a thread") {
                let quoted = context(text, url: url, location: location)
                fix(String(localized: "Address this pull request feedback:\n\n\(quoted)"))
            }
        }
    }

    private func context(_ text: String, url: URL, location: String?) -> String {
        let source = safeCommentLink(url) ?? details.url
        return ([details.pullRequest.title, source.absoluteString] + [location].compactMap { $0 })
            .joined(separator: "\n") + "\n\n" + String(text.prefix(16_000))
    }

    private func newComment(target: GitHubPullRequestActivityTarget) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            PullRequestMarkdownEditor(text: $session.comment, details: details, mentions: session.mentions)
                .disabled(session.busy)
            HStack {
                Button("Post comment") { postComment(target) }
                    .accessibilityIdentifier("pr-post-comment")
                if let lifecycle, lifecycle.matches(details),
                   let action = lifecycle.actions.first(where: { $0 == .close || $0 == .reopen }) {
                    Button {
                        if action == .close && !confirmingClose {
                            confirmingClose = true
                        } else {
                            confirmingClose = false
                            postComment(target, followedBy: (action, lifecycle))
                        }
                    } label: {
                        if action == .reopen { Text("Reopen with comment") }
                        else if confirmingClose { Text("Confirm close?") }
                        else { Text("Close with comment") }
                    }
                    .accessibilityIdentifier("pr-post-comment-with-state")
                    if confirmingClose {
                        Button("Cancel") { confirmingClose = false }
                    }
                }
            }
            .disabled(session.busy || session.comment.isPullRequestDraftBlank)
            .onChange(of: session.comment) { confirmingClose = false }
        }
    }

    private func postComment(_ target: GitHubPullRequestActivityTarget,
                             followedBy change: (action: GitHubPullRequestAction, snapshot: GitHubPullRequestLifecycle)? = nil) {
        let changeState: (() async throws -> Void)? = change.map { change in
            {
                defer { refresh() }
                _ = try await reader.performPullRequestAction(change.action, on: change.snapshot)
            }
        }
        session.perform {
            try await session.postComment({ body in
                if let change {
                    let current = try await reader.pullRequestLifecycle(for: details.reference)
                    guard current.matches(details), current.hasSameRevision(as: change.snapshot),
                          current.actions.contains(change.action) else { throw GitHubPullRequestActionError.changed }
                }
                try await reader.writePullRequestActivity(.comment(body), details: details, expected: target)
            }, then: changeState)
        } onSuccess: {}
    }

    private func replyEditor(_ thread: GitHubPullRequestActivity.Thread,
                             target: GitHubPullRequestActivityTarget) -> some View {
        let binding = Binding(get: { session.replies[thread.id] ?? "" }, set: { session.replies[thread.id] = $0 })
        return VStack(alignment: .leading, spacing: 8) {
            PullRequestMarkdownEditor(text: binding, details: details, mentions: session.mentions)
                .disabled(session.busy)
            HStack {
                Button("Cancel") { session.openReplies.remove(thread.id) }.disabled(session.busy)
                Button("Reply") {
                    write(.reply(threadID: thread.id, body: binding.wrappedValue), target: target) {
                        session.replies[thread.id] = nil
                        session.openReplies.remove(thread.id)
                    }
                }
                .disabled(session.busy || binding.wrappedValue.isPullRequestDraftBlank)
            }
        }
    }

    private func editEditor(_ comment: GitHubPullRequestActivity.Comment,
                             target: GitHubPullRequestActivityTarget) -> some View {
        let binding = Binding(get: { session.edits[comment.id] ?? comment.body }, set: { session.edits[comment.id] = $0 })
        return VStack(alignment: .leading, spacing: 8) {
            PullRequestMarkdownEditor(text: binding, details: details, mentions: session.mentions)
                .disabled(session.busy)
            HStack {
                Button("Cancel") { session.edits[comment.id] = nil }.disabled(session.busy)
                Button("Save") {
                    write(.edit(id: comment.id, kind: comment.kind, body: binding.wrappedValue), target: target) {
                        session.edits[comment.id] = nil
                    }
                }
                .disabled(session.busy || binding.wrappedValue.isPullRequestDraftBlank)
            }
        }
    }

    private func verdictLabel(_ state: String?) -> String? {
        switch state {
        case "APPROVED": String(localized: "Approved")
        case "CHANGES_REQUESTED": String(localized: "Changes requested")
        case "DISMISSED": String(localized: "Review dismissed")
        case "COMMENTED": String(localized: "Reviewed")
        default: nil
        }
    }

    private func safeCommentLink(_ url: URL) -> URL? {
        GitHubPullRequestReference(url: url.absoluteString) == details.reference ? url : nil
    }

    private func load() async {
        reading = true
        readError = nil
        if activity?.target.reference != details.reference || activity?.target.headOID != details.headOID {
            activity = nil
        }
        do {
            let result = try await reader.pullRequestActivity(for: details)
            guard !Task.isCancelled else { return }
            activity = result
            session.record(result, head: details.headOID)
        } catch {
            guard !Task.isCancelled else { return }
            activity = nil
            readError = error.localizedDescription
        }
        reading = false
    }

    private func write(_ change: GitHubPullRequestActivityChange, target: GitHubPullRequestActivityTarget,
                       completion: @escaping () -> Void = {}) {
        session.perform {
            try await reader.writePullRequestActivity(change, details: details, expected: target)
        } onSuccess: {
            completion()
        }
    }
}

private struct PullRequestActivityCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.secondary.opacity(0.17)))
    }
}

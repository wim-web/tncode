import SwiftUI

@MainActor
struct PullRequestActivityView: View {
    enum Mode { case summary, timeline }

    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let mode: Mode
    let revealURL: URL?
    let revealID: UUID?
    let lifecycle: GitHubPullRequestLifecycle?
    let createdAt: Date?
    let refresh: () -> Void

    @Environment(\.pullRequestPanelActions) private var actions
    @AppStorage("pullRequestTimelineNewestFirst") private var newestFirst = true
    @AppStorage("pullRequestDiscussionNewestFirst") private var discussionNewestFirst = true
    @AppStorage("pullRequestFindingsOnly") private var findingsOnly = false
    @AppStorage("pullRequestUnresolvedOnly") private var unresolvedOnly = false
    @AppStorage("pullRequestShowBots") private var showBots = true
    @ObservedObject private var session: PullRequestActivitySession
    @Environment(\.toasts) private var toasts
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    @State private var expandedComments = Set<String>()
    @State private var foldedReveal: RevealPosition?
    private var palette: T3Palette { T3Palette(colorScheme, themes) }
    private var activity: GitHubPullRequestActivity? { session.activity(for: details) }

    init(reader: GitHubReader, details: GitHubPullRequestDetails, mode: Mode,
         revealURL: URL? = nil, revealID: UUID? = nil, session: PullRequestActivitySession, lifecycle: GitHubPullRequestLifecycle?,
         createdAt: Date? = nil, refresh: @escaping () -> Void) {
        self.reader = reader
        self.details = details
        self.mode = mode
        self.revealURL = revealURL
        self.revealID = revealID
        self.lifecycle = lifecycle
        self.createdAt = createdAt ?? details.createdAt
        self.refresh = refresh
        self.session = session
    }

    private struct Request: Hashable {
        let reference: GitHubPullRequestReference
        let head: String
        let revision: Int
        let directory: String
        let updatedAt: Date?
    }

    private var request: Request {
        Request(reference: details.reference, head: details.headOID, revision: session.revision, directory: reader.directory, updatedAt: details.updatedAt)
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.body")
        Group {
            switch mode {
            case .summary:
                discussion
            case .timeline:
                timeline
            }
        }
        .task(id: request) { await session.prefetch(reader: reader, details: details) }
    }

    private var revealedEntry: GitHubPullRequestActivity.Entry? {
        revealURL.flatMap { activity?.entry(for: $0) }
    }

    private var discussion: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.discussion")
        return LazyVStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 5) {
                Text("Discussion").t3Font(.headline)
                Spacer(minLength: 0)
                Menu {
                    Toggle("Findings only", isOn: $findingsOnly)
                    Toggle("Unresolved only", isOn: $unresolvedOnly)
                    Toggle("Show bots", isOn: $showBots)
                } label: {
                    Label("Filter discussion", systemImage: "line.3.horizontal.decrease").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton).fixedSize()
                ActivityOrderButton(newestFirst: $discussionNewestFirst)
            }
            status
            if let activity {
                let filter = GitHubPullRequestActivity.Filter(
                    findingsOnly: findingsOnly, unresolvedOnly: unresolvedOnly, showBots: showBots
                )
                let entries = activity.entries.filter(filter.includes)
                if entries.isEmpty && !session.reading && session.readError == nil {
                    Text("No matching pull request activity.").t3Font(.callout).foregroundStyle(.secondary)
                }
                ForEach(discussionNewestFirst ? Array(entries.reversed()) : entries) { entry in
                    event(entry, target: activity.target)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("pr-discussion")
    }

    @ViewBuilder private var status: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.status")
        if let error = session.readError {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: error).t3Font(.callout).foregroundStyle(.secondary)
                Button("Refresh pull request", action: refresh)
            }
        } else if session.reading {
            ProgressView("Loading pull request activity…")
                .t3Font(.caption).controlSize(.small).foregroundStyle(.secondary)
        }
        if let error = session.error {
            Text(verbatim: error).t3Font(.callout).foregroundStyle(.red)
        }
    }

    private struct RevealPosition: Equatable {
        let row: String
        let group: String?
        let entry: String
        let url: URL?
        let request: UUID?
    }

    private var timeline: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.timeline")
        let rows = session.timeline(for: details, openedAt: createdAt, newestFirst: newestFirst)
        let revealed = revealedEntry
        let position = revealed.flatMap { entry in
            rows.first(where: { $0.contains(entry.id) }).map { row in
                let group: String?
                if case .group(let first, _) = row { group = first.id } else { group = nil }
                return RevealPosition(row: row.id, group: group, entry: entry.id, url: revealURL, request: revealID)
            }
        }
        return GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { row in
                            timelineRow(row, reveal: position?.row == row.id ? position : nil)
                                .padding(.bottom, 18)
                                .id(row.id)
                        }
                        status
                    }
                    .frame(maxWidth: .infinity, minHeight: max(0, geometry.size.height - 40), alignment: .topLeading)
                    .background(alignment: .leading) {
                        Rectangle().fill(palette.border.opacity(0.55)).frame(width: 1)
                            .padding(.leading, 15).padding(.vertical, 8)
                    }
                    .frame(maxWidth: 768)
                    .padding(.horizontal, 22).padding(.vertical, 20)
                    .frame(maxWidth: .infinity)
                    .reportPullRequestScrollOffset()
                }
                .task(id: position) {
                    guard let position, let revealed else { return }
                    if let group = position.group, foldedReveal != position {
                        expandedComments.insert(group)
                    }
                    proxy.scrollTo(position.row, anchor: .center)
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    if case .thread(let thread) = revealed,
                       let anchor = revealURL.flatMap(GitHubPullRequestReference.normalizedAnchor),
                       let reply = thread.comments.first(where: { GitHubPullRequestReference.normalizedAnchor(in: $0.url) == anchor }) {
                        proxy.scrollTo(reply.id, anchor: .center)
                    } else {
                        proxy.scrollTo(revealed.id, anchor: .center)
                    }
                }
            }
        }
        .accessibilityIdentifier("pr-timeline")
    }

    @ViewBuilder private func timelineRow(_ row: PullRequestTimelineRow, reveal: RevealPosition?) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.timelineRow")
        HStack(alignment: .top, spacing: 16) {
            marker(row)
                .padding(.top, 4)
            VStack(alignment: .leading, spacing: 6) {
                switch row {
                case .opened:
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let login = details.pullRequest.author?.login {
                            Text(verbatim: login)
                        }
                        Text("Pull request opened")
                    }
                    .t3Font(.callout, weight: .semibold)
                    if let createdAt { timestamp(createdAt) }
                case .event(let entry):
                    if let activity { event(entry, target: activity.target) }
                case .group(let first, let remaining):
                    let comments = [first] + remaining
                    let open = expandedComments.contains(first.id) || (reveal != nil && reveal != foldedReveal)
                    Button {
                        if open {
                            expandedComments.remove(first.id)
                            foldedReveal = reveal
                        } else {
                            expandedComments.insert(first.id)
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Group {
                                    if comments.count == 1 { Text("1 comment") }
                                    else { Text("\(comments.count) comments") }
                                }.t3Font(.callout, weight: .semibold)
                                let authors = Set(comments.compactMap { $0.author?.login }).count
                                HStack(spacing: 4) {
                                    if authors == 1 { Text("1 author") } else { Text("\(authors) authors") }
                                    Text(verbatim: "·")
                                    timestamp(first.date)
                                }.t3Font(.caption).foregroundStyle(palette.mutedForeground)
                            }
                            Spacer(minLength: 2)
                            Image(systemName: open ? "chevron.up" : "chevron.down")
                                .t3GlyphFont(size: 10).foregroundStyle(palette.mutedForeground)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(open ? palette.foreground : palette.mutedForeground)
                    if open, let activity {
                        ForEach(comments) { comment in
                            commentCard(comment, target: activity.target, allowsHandoff: true)
                                .padding(8)
                                .background {
                                    if comment.id == revealedEntry?.id {
                                        RoundedRectangle(cornerRadius: 6).fill(palette.rowSelected)
                                    }
                                }
                                .id(comment.id)
                        }
                    }
                }
            }.padding(.vertical, 5)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func marker(_ row: PullRequestTimelineRow) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.marker")
        let fallback = Group {
            if let login = row.author, let initial = login.first {
                Text(verbatim: String(initial).uppercased())
                    .t3Font(.caption, weight: .semibold)
                    .frame(width: 28, height: 28)
                    .background(palette.muted.opacity(0.65), in: Circle())
            } else {
                LucideIcon(row.glyph, size: 14)
            }
        }
        return Group {
            if let url = row.avatarURL {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                            .frame(width: 28, height: 28)
                            .clipShape(Circle())
                    } else {
                        fallback
                    }
                }
            } else {
                fallback
            }
        }
        .foregroundStyle(palette.mutedForeground)
        .frame(width: 32, height: 32)
        .background(palette.canvas)
        .accessibilityHidden(true)
    }

    private func timestamp(_ date: Date) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.timestamp")
        return Text(date, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
            .t3Font(.caption).foregroundStyle(palette.mutedForeground)
            .help(date.formatted())
    }

    @ViewBuilder
    private func event(_ entry: GitHubPullRequestActivity.Entry, target: GitHubPullRequestActivityTarget) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.event")
        switch entry {
        case .comment(let comment):
            commentCard(comment, target: target, allowsHandoff: true)
        case .thread(let thread):
            threadCard(thread, target: target)
        case .commit(_, let commit):
            let label = HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: commit.messageHeadline).t3Font(.callout, weight: .semibold)
                        .lineLimit(2).multilineTextAlignment(.leading)
                    HStack(spacing: 7) {
                        Text(verbatim: String(commit.oid.prefix(7))).t3Font(.caption, design: .monospaced)
                        timestamp(commit.committedDate)
                    }.foregroundStyle(palette.mutedForeground)
                }
                Spacer(minLength: 0)
                if let additions = commit.additions, let deletions = commit.deletions {
                    HStack(spacing: 4) {
                        Text(verbatim: "+\(additions)").foregroundStyle(palette.success)
                        Text(verbatim: "−\(deletions)").foregroundStyle(palette.destructive)
                    }.t3Font(.caption, design: .monospaced)
                }
            }.contentShape(Rectangle())
            if let openCommit = actions.openCommit {
                Button { openCommit(commit.oid) } label: { label }.buttonStyle(.plain)
            } else {
                Link(destination: details.url.appending(path: "commits/\(commit.oid)")) { label }.buttonStyle(.plain)
            }
        case .history(_, let history):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let actor = history.actor { Text(verbatim: actor.login) }
                Text(verbatim: history.title)
            }.t3Font(.callout, weight: .semibold)
            timestamp(history.createdAt)
            if let detail = history.detail {
                PullRequestMarkdown(text: detail, baseURL: details.url)
            }
        }
    }

    private func threadCard(_ thread: GitHubPullRequestActivity.Thread,
                            target: GitHubPullRequestActivityTarget) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.threadCard")
        return VStack(alignment: .leading, spacing: 8) {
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
                        if let anchor = revealURL.flatMap(GitHubPullRequestReference.normalizedAnchor),
                           GitHubPullRequestReference.normalizedAnchor(in: comment.url) == anchor {
                            RoundedRectangle(cornerRadius: 4).fill(Color.accentColor.opacity(0.12))
                        }
                    }
                    .id(comment.id)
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
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.commentCard")
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                byline(comment)
                if let verdict = verdictLabel(comment.state) {
                    Text(verbatim: verdict).t3Font(.caption, weight: .semibold)
                }
                if comment.lastEditedAt != nil {
                    Text("Edited").t3Font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if comment.viewerCanReact { reactionMenu(comment, target: target) }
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
                }.buttonStyle(T3SmallButtonStyle(kind: .ghost, height: 22))
            }
        }
    }

    private func byline(_ comment: GitHubPullRequestActivity.Comment) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.byline")
        return VStack(alignment: .leading, spacing: 3) {
            if let author = comment.author {
                Text(verbatim: author.login).t3Font(.callout, weight: .semibold)
            } else {
                Text("Unknown author").t3Font(.callout)
            }
            if mode == .timeline, comment.kind == .discussion {
                Text("Commented").t3Font(.callout).foregroundStyle(palette.mutedForeground)
            }
            timestamp(comment.date)
        }
    }

    @ViewBuilder
    private func reactions(_ comment: GitHubPullRequestActivity.Comment,
                           target: GitHubPullRequestActivityTarget) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.reactions")
        let groups = (comment.reactionGroups ?? []).filter { $0.reactors.totalCount > 0 }
        if !groups.isEmpty {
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
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    private func reactionMenu(_ comment: GitHubPullRequestActivity.Comment,
                              target: GitHubPullRequestActivityTarget) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.reactionMenu")
        let groups = comment.reactionGroups ?? []
        return Menu {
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
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(session.busy)
    }

    @ViewBuilder
    private func handoff(_ text: String, url: URL, location: String?, canFix: Bool) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.handoff")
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

    private func replyEditor(_ thread: GitHubPullRequestActivity.Thread,
                             target: GitHubPullRequestActivityTarget) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.replyEditor")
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
        let _ = DiagnosticActivity.shared.count("PullRequestActivityView.editEditor")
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

    private func write(_ change: GitHubPullRequestActivityChange, target: GitHubPullRequestActivityTarget,
                       completion: @escaping () -> Void = {}) {
        session.perform({
            try await reader.writePullRequestActivity(change, details: details, expected: target)
        }, failure: PullRequestWriteFailure(change), toasts: toasts) {
            completion()
        }
    }
}

@MainActor
struct PullRequestCommentComposer: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    @ObservedObject var session: PullRequestActivitySession
    let lifecycle: GitHubPullRequestLifecycle?
    let target: GitHubPullRequestActivityTarget
    let refresh: () -> Void
    let dismiss: () -> Void
    @State private var confirmingClose = false
    @Environment(\.toasts) private var toasts

    init(reader: GitHubReader, details: GitHubPullRequestDetails, session: PullRequestActivitySession,
         lifecycle: GitHubPullRequestLifecycle?, target: GitHubPullRequestActivityTarget,
         dismiss: @escaping () -> Void, refresh: @escaping () -> Void) {
        self.reader = reader
        self.details = details
        self.session = session
        self.lifecycle = lifecycle
        self.target = target
        self.dismiss = dismiss
        self.refresh = refresh
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestCommentComposer.body")
        VStack(alignment: .leading, spacing: 8) {
            PullRequestMarkdownEditor(text: $session.comment, details: details, mentions: session.mentions,
                                     placeholder: "Leave a comment")
                .disabled(session.busy)
            HStack {
                Spacer(minLength: 0)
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
                Button("Comment") { postComment(target) }
                    .accessibilityIdentifier("pr-post-comment")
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
        session.perform({
            try await session.postComment({ body in
                if let change {
                    let current = try await reader.pullRequestLifecycle(for: details.reference)
                    guard current.matches(details), current.hasSameRevision(as: change.snapshot),
                          current.actions.contains(change.action) else { throw GitHubPullRequestActionError.changed }
                }
                try await reader.writePullRequestActivity(.comment(body), details: details, expected: target)
            }, then: changeState)
        }, failure: .comment, toasts: toasts) { dismiss() }
    }
}

struct PullRequestTimelineOrderButton: View {
    @AppStorage("pullRequestTimelineNewestFirst") private var newestFirst = true

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestTimelineOrderButton.body")
        ActivityOrderButton(newestFirst: $newestFirst)
    }
}

private struct ActivityOrderButton: View {
    @Binding var newestFirst: Bool

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ActivityOrderButton.body")
        Button { newestFirst.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down").t3GlyphFont(size: 10)
                if newestFirst { Text("Newest first") } else { Text("Oldest first") }
            }
            .t3Font(.caption, weight: .medium)
            .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("Timeline order")
    }
}

enum PullRequestTimelineRow: Identifiable {
    typealias Entry = GitHubPullRequestActivity.Entry
    typealias Comment = GitHubPullRequestActivity.Comment
    case opened
    case event(Entry)
    case group(Comment, [Comment])

    var id: String {
        switch self {
        case .opened: "lifecycle-opened"
        case .event(let entry): entry.id
        case .group(let first, _): "group-" + first.id
        }
    }

    func contains(_ entryID: String) -> Bool {
        switch self {
        case .opened: false
        case .event(let entry): entry.id == entryID
        case .group(let first, let rest): first.id == entryID || rest.contains { $0.id == entryID }
        }
    }

    var author: String? {
        switch self {
        case .group(let first, _): first.author?.login
        case .event(.commit(_, let commit)): commit.author?.user?.login ?? commit.author?.name
        case .event(.comment(let comment)): comment.author?.login
        case .event(.thread(let thread)): thread.root.author?.login
        default: nil
        }
    }

    var avatarURL: URL? {
        guard case .event(.commit(_, let commit)) = self,
              let url = commit.author?.avatarUrl, !url.isEmpty else { return nil }
        return URL(string: url)
    }

    var glyph: LucideGlyph {
        switch self {
        case .opened: .gitPullRequestArrow
        case .event(.commit): .gitBranch
        case .event(.history(_, let history)):
            switch history.kind {
            case "ClosedEvent": .gitPullRequestClosed
            case "ReopenedEvent": .gitPullRequestArrow
            case "MergedEvent": .gitMerge
            default: .history
            }
        default: .messageSquare
        }
    }

    static func ordered(_ entries: [Entry], openedAt: Date?, newestFirst: Bool) -> [Self] {
        var events = entries.map(Self.event)
        let index = openedAt.map { opened in entries.firstIndex { $0.date >= opened } ?? entries.endIndex } ?? 0
        events.insert(.opened, at: index)
        if newestFirst { events.reverse() }
        var rows: [Self] = []
        var comments: [Comment] = []
        func finishConversation() {
            guard let first = comments.first else { return }
            rows.append(.group(first, Array(comments.dropFirst())))
            comments.removeAll(keepingCapacity: true)
        }
        for event in events {
            if case .event(.comment(let comment)) = event, !comment.isVerdict && comment.state != "DISMISSED" {
                comments.append(comment)
            } else {
                finishConversation()
                rows.append(event)
            }
        }
        finishConversation()
        return rows
    }
}

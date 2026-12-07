import SwiftUI

@MainActor
final class PullRequestActivitySession: ObservableObject {
    private let didWrite: () -> Void
    init(didWrite: @escaping () -> Void = {}) { self.didWrite = didWrite }
    @Published private(set) var busy = false
    @Published private(set) var revision = 0
    @Published private(set) var error: String?
    var mentions: [String] { snapshot?.participants ?? [] }
    @Published var comment = ""
    @Published var replies: [String: String] = [:]
    @Published var openReplies: Set<String> = []
    @Published var edits: [String: String] = [:]

    @Published private(set) var readError: String?
    @Published private(set) var reading = false
    @Published private var snapshot: GitHubPullRequestActivity?
    private var directory: String?
    private var reference: GitHubPullRequestReference?
    private var head: String?
    private var updatedAt: Date?
    private var readTask: Task<Void, Never>?
    private var generation = UUID()

    func activity(for details: GitHubPullRequestDetails) -> GitHubPullRequestActivity? {
        guard reference == details.reference, head == details.headOID, updatedAt == details.updatedAt else { return nil }
        return snapshot
        countChanges(as: "PullRequestActivitySession change")
    }

    func invalidateRead() {
        clearRead()
        revision += 1
    }

    private func clearRead() {
        generation = UUID()
        readTask?.cancel()
        readTask = nil
        snapshot = nil
        rowCache = nil
        readError = nil
        reading = false
    }

    func prefetch(reader: GitHubReader, details: GitHubPullRequestDetails) async {
        guard !Task.isCancelled else { return }
        if reference != details.reference || head != details.headOID || updatedAt != details.updatedAt || directory != reader.directory {
            clearRead()
            reference = details.reference
            head = details.headOID
            updatedAt = details.updatedAt
            directory = reader.directory
        }
        if let readTask {
            await readTask.value
            return
        }
        if snapshot != nil && readError == nil { return }

        let generation = self.generation
        reading = true
        readError = nil
        let task = Task { [weak self] in
            do {
                _ = try await reader.pullRequestActivity(for: details) { [weak self] page in
                    guard let self, self.generation == generation else { return }
                    self.rowCache = nil
                    self.snapshot = page
                }
            } catch {
                guard let self, self.generation == generation else { return }
                if let error = error as? GitHubPullRequestActivityError,
                   error == .headChanged || error == .selectionChanged {
                    self.snapshot = nil
                }
                self.readError = error.localizedDescription
            }
            guard let self, self.generation == generation else { return }
            self.reading = false
            self.readTask = nil
        }
        readTask = task
        await task.value
    }

    var counts: (comments: Int, commits: Int) { snapshot?.counts ?? (0, 0) }

    func findings(for head: String) -> [String] {
        guard let snapshot, snapshot.target.headOID == head else { return [] }
        return snapshot.unresolvedFindings
    }

    private var rowCache: (opened: Date?, newest: Bool, rows: [PullRequestTimelineRow])?

    func timeline(for details: GitHubPullRequestDetails, openedAt: Date?, newestFirst: Bool) -> [PullRequestTimelineRow] {
        guard let snapshot = activity(for: details) else { return [.opened] }
        if let rowCache, rowCache.opened == openedAt, rowCache.newest == newestFirst { return rowCache.rows }
        let rows = PullRequestTimelineRow.ordered(snapshot.entries, openedAt: openedAt, newestFirst: newestFirst)
        rowCache = (openedAt, newestFirst, rows)
        return rows
    }

    func postComment(_ post: (String) async throws -> Void,
                     then changeState: (() async throws -> Void)? = nil) async throws {
        let submitted = comment
        guard !submitted.isPullRequestDraftBlank else { throw GitHubPullRequestActivityError.invalidComment }
        try await post(submitted)
        if comment == submitted { comment = "" }
        do {
            try await changeState?()
        } catch {
            throw GitHubPullRequestActivityError.commentPosted(error.localizedDescription)
        }
    }

    /// Runs a write. When the host refuses it, T3 Code's toast `failure` says so if the window's toasts are given;
    /// tncode's own checks (a changed head, an empty review, a comment posted before a state change failed) and
    /// a missing toast center keep the message under the composer.
    func perform(_ operation: @escaping () async throws -> Void, failure: PullRequestWriteFailure? = nil,
                 toasts: ToastCenter? = nil, onSuccess: @escaping () -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await operation()
                onSuccess()
            } catch {
                let checked = (error as? GitHubPullRequestActivityError).map { $0 != .rejected } ?? false
                if let failure, let toasts, !checked {
                    toasts.add(.error, title: failure.title, description: failure.description)
                } else {
                    self.error = error.localizedDescription
                }
            }
            invalidateRead()
            didWrite()
        }
    }
}

/// T3 Code's toast for a pull request write the host refused.
struct PullRequestWriteFailure: Equatable {
    let title: String
    var description: String?

    static var review: Self {
        Self(title: String(localized: "The review could not be submitted"),
             description: String(localized: "The host refused the review. Your draft is still here to try again."))
    }

    static var comment: Self { Self(title: String(localized: "Could not post the comment")) }

    init(title: String, description: String? = nil) {
        self.title = title
        self.description = description
    }

    init(_ change: GitHubPullRequestActivityChange) {
        switch change {
        case .comment, .reply: self = .comment
        case .edit: self.init(title: String(localized: "Could not save the comment"))
        case .setResolved: self.init(title: String(localized: "The conversation could not be updated"))
        case .setReaction: self.init(title: String(localized: "The reaction could not be saved"))
        }
    }
}

@MainActor
struct PullRequestReviewComposer: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    @ObservedObject var draft: PullRequestReviewDraft
    @ObservedObject var session: PullRequestActivitySession
    let target: GitHubPullRequestActivityTarget
    let dismiss: () -> Void
    let refresh: () -> Void
    @State private var verdict = GitHubPullRequestReviewVerdict.comment
    @Environment(\.toasts) private var toasts

    private var hasStaleComments: Bool { draft.comments.contains { $0.headOID != details.headOID } }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestReviewComposer.body")
        VStack(alignment: .leading, spacing: 12) {
            if hasStaleComments {
                Text("The pull request head changed. Refresh and review your line comments before submitting.")
                    .foregroundStyle(.red)
            }
            PullRequestMarkdownEditor(text: $draft.body, details: details, mentions: session.mentions,
                                      placeholder: "Summarize your review or add line comments")
                .disabled(session.busy)
            if !draft.comments.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Queued line comments (\(draft.comments.count))").t3Font(.callout, weight: .semibold)
                        ForEach($draft.comments) { $comment in
                            let id = comment.id
                            let line = comment.startLine.map { "\($0)–\(comment.line)" } ?? String(comment.line)
                            DisclosureGroup {
                                PullRequestMarkdownEditor(text: $comment.body, details: details, mentions: session.mentions)
                            } label: {
                                HStack {
                                    Text(verbatim: "\(comment.path):\(line)")
                                        .t3Font(.caption, design: .monospaced)
                                    Spacer()
                                    if comment.headOID != details.headOID {
                                        Text("Outdated").t3Font(.caption)
                                    }
                                    Button("Remove") { draft.comments.removeAll { $0.id == id } }
                                        .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                    .disabled(session.busy)
                }
                .frame(height: 96)
            }
            HStack(spacing: 8) {
                if hasStaleComments { Button("Refresh pull request", action: refresh) }
                Spacer(minLength: 0)
                Picker("Review verdict", selection: $verdict) {
                    ForEach(GitHubPullRequestReviewVerdict.allCases.filter(target.allows)) { choice in
                        Text(verbatim: choice.label).tag(choice)
                    }
                }
                .labelsHidden().fixedSize().disabled(session.busy)
                if session.busy { ProgressView().controlSize(.small) }
                Button("Submit review", action: submit)
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("pr-submit-review")
            }
        }
        .onChange(of: target.viewerID) { if !target.allows(verdict) { verdict = .comment } }
    }

    private var canSubmit: Bool {
        guard target.allows(verdict), !session.busy, !hasStaleComments,
              draft.comments.allSatisfy({ !$0.body.isPullRequestDraftBlank }) else { return false }
        return verdict == .approve || !draft.body.isPullRequestDraftBlank || (verdict == .comment && !draft.comments.isEmpty)
    }

    private func submit() {
        guard canSubmit else { return }
        let body = draft.body
        let comments = draft.comments
        let verdict = verdict
        session.perform({
            try await reader.submitPullRequestReview(verdict, body: body, comments: comments, details: details, expected: target)
        }, failure: .review, toasts: toasts) {
            if draft.body == body { draft.body = "" }
            draft.comments.removeAll { comments.contains($0) }
            dismiss()
            refresh()
        }
    }
}

struct PullRequestMarkdownEditor: View {
    @Binding var text: String
    let details: GitHubPullRequestDetails
    let mentions: [String]

    var placeholder: LocalizedStringKey?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    @State private var preview = false

    private var participants: [String] {
        Array(Set(mentions + [details.pullRequest.author?.login].compactMap { $0 })).sorted()
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestMarkdownEditor.body")
        VStack(alignment: .leading, spacing: 6) {
            if placeholder == nil {
                HStack {
                    Picker("Comment mode", selection: $preview) {
                        Text("Write").tag(false)
                        Text("Preview").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    if !preview {
                        Menu {
                            ForEach(participants, id: \.self) { login in
                                Button { insert("@\(login)") } label: { Text(verbatim: "@\(login)") }
                            }
                        } label: {
                            Label("Mention participant", systemImage: "at").labelStyle(.iconOnly)
                        }
                        .fixedSize()
                        .disabled(participants.isEmpty)
                        Button { insert("#\(details.reference.number)") } label: {
                            Label("Reference this pull request", systemImage: "number").labelStyle(.iconOnly)
                        }
                    }
                }
            }
            Group {
                if preview {
                    if text.isPullRequestDraftBlank {
                        Text("No text to preview.").foregroundStyle(.secondary)
                    } else {
                        PullRequestMarkdown(text: text, baseURL: details.url)
                    }
                } else {
                    TextEditor(text: $text)
                        .t3Font(.callout)
                        .scrollContentBackground(.hidden)
                        .overlay(alignment: .topLeading) {
                            if let placeholder, text.isEmpty {
                                Text(placeholder).t3Font(.callout).foregroundStyle(.secondary)
                                    .padding(.leading, 5).padding(.top, 2).allowsHitTesting(false)
                            }
                        }
                        .accessibilityLabel("Comment")
                }
            }
            .padding(6)
            .frame(minHeight: 70, alignment: .topLeading)
            .frame(height: placeholder == nil ? nil : 72, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(T3Palette(colorScheme, themes).canvas, in: RoundedRectangle(cornerRadius: 7))
            .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(T3Palette(colorScheme, themes).border) }
            .contextMenu {
                Button(preview ? "Write" : "Preview") { preview.toggle() }
                if !preview {
                    Menu("Mention participant") {
                        ForEach(participants, id: \.self) { login in Button("@" + login) { insert("@" + login) } }
                    }
                    .disabled(participants.isEmpty)
                    Button("Reference this pull request") { insert("#\(details.reference.number)") }
                }
            }
        }
    }

    private func insert(_ token: String) {
        let separator = text.last?.isWhitespace == false ? " " : ""
        text += "\(separator)\(token) "
    }
}

extension String {
    var isPullRequestDraftBlank: Bool { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

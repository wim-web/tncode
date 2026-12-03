import SwiftUI

@MainActor
final class PullRequestActivitySession: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var revision = 0
    @Published private(set) var error: String?
    @Published private(set) var mentions: [String] = []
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
        readError = nil
        reading = false
        mentions = []
        findingsHead = nil
        openFindings = []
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
                    self.snapshot = page
                    self.record(page, head: details.headOID)
                }
            } catch {
                guard let self, self.generation == generation else { return }
                if let error = error as? GitHubPullRequestActivityError,
                   error == .headChanged || error == .selectionChanged {
                    self.snapshot = nil
                    self.mentions = []
                    self.openFindings = []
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

    private var findingsHead: String?
    @Published private var openFindings: [String] = []

    func findings(for head: String) -> [String] { findingsHead == head ? openFindings : [] }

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

    private func record(_ activity: GitHubPullRequestActivity, head: String) {
        var logins = Set<String>()
        var findings: [String] = []
        for entry in activity.entries {
            switch entry {
            case .comment(let comment):
                if let author = comment.author, !author.isBot { logins.insert(author.login) }
            case .thread(let thread):
                if !thread.isResolved && !thread.isOutdated {
                    findings.append("\(thread.path) \(thread.root.url.absoluteString)\n\(thread.root.body)")
                }
                for comment in thread.comments {
                    if let author = comment.author, !author.isBot { logins.insert(author.login) }
                }
            case .commit, .history:
                break
            }
        }
        mentions = logins.sorted()
        findingsHead = head
        openFindings = findings
    }

    func perform(_ operation: @escaping () async throws -> Void, onSuccess: @escaping () -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await operation()
                onSuccess()
            } catch {
                self.error = error.localizedDescription
            }
            invalidateRead()
        }
    }
}

@MainActor
struct PullRequestReviewComposer: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    @ObservedObject var draft: PullRequestReviewDraft
    let refresh: () -> Void

    @ObservedObject private var session: PullRequestActivitySession
    @Environment(\.dismiss) private var dismiss
    @State private var target: GitHubPullRequestActivityTarget?
    @State private var loadError: String?
    @State private var verdict = GitHubPullRequestReviewVerdict.comment

    init(reader: GitHubReader, details: GitHubPullRequestDetails, draft: PullRequestReviewDraft,
         session: PullRequestActivitySession, refresh: @escaping () -> Void) {
        self.reader = reader
        self.details = details
        self.draft = draft
        self.refresh = refresh
        self.session = session
    }

    private var hasStaleComments: Bool { draft.comments.contains { $0.headOID != details.headOID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Submit review").t3Font(.headline)
            if let loadError {
                Text(verbatim: loadError).foregroundStyle(.red)
            } else if target == nil {
                ProgressView("Checking review permissions…")
            } else if target?.allows(.comment) != true {
                Text("Your GitHub account can’t make this change.").foregroundStyle(.secondary)
            }
            if let error = session.error {
                Text(verbatim: error).foregroundStyle(.red)
            }
            if hasStaleComments {
                Text("The pull request head changed. Refresh and review your line comments before submitting.")
                    .foregroundStyle(.red)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    PullRequestMarkdownEditor(text: $draft.body, details: details, mentions: session.mentions)
                    if !draft.comments.isEmpty {
                        Text("Queued line comments (\(draft.comments.count))").t3Font(.callout, weight: .semibold)
                    }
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
                .padding(.trailing, 2)
            }
            if let target, target.allows(.comment) {
                Picker("Review verdict", selection: $verdict) {
                    ForEach(GitHubPullRequestReviewVerdict.allCases.filter(target.allows)) { verdict in
                        Text(verbatim: verdict.label).tag(verdict)
                    }
                }
                .disabled(session.busy)
            }
            HStack {
                Button("Cancel") { dismiss() }
                if loadError != nil || hasStaleComments {
                    Button("Refresh pull request", action: refresh)
                }
                Spacer()
                if session.busy { ProgressView().controlSize(.small) }
                Button("Submit review", action: submit)
                    .disabled(!canSubmit)
                    .accessibilityIdentifier("pr-submit-review")
            }
        }
        .padding(18)
        .frame(minWidth: 320, idealWidth: 440, minHeight: 250, idealHeight: 410)
        .task(id: details.reference.url.absoluteString + details.headOID) {
            target = nil
            loadError = nil
            do {
                let value = try await reader.pullRequestActivityTarget(for: details)
                guard !Task.isCancelled else { return }
                target = value
                loadError = nil
                if !value.allows(verdict) { verdict = .comment }
            } catch {
                guard !Task.isCancelled else { return }
                target = nil
                loadError = error.localizedDescription
            }
        }
    }

    private var canSubmit: Bool {
        guard target?.allows(verdict) == true, !session.busy, !hasStaleComments,
              draft.comments.allSatisfy({ !$0.body.isPullRequestDraftBlank }) else { return false }
        return verdict == .approve || !draft.body.isPullRequestDraftBlank || (verdict == .comment && !draft.comments.isEmpty)
    }

    private func submit() {
        guard canSubmit, let target else { return }
        let body = draft.body
        let comments = draft.comments
        let verdict = verdict
        session.perform {
            try await reader.submitPullRequestReview(verdict, body: body, comments: comments, details: details, expected: target)
        } onSuccess: {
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

    @State private var preview = false

    private var participants: [String] {
        Array(Set(mentions + [details.pullRequest.author?.login].compactMap { $0 })).sorted()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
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
                        .accessibilityLabel("Comment")
                }
            }
            .padding(6)
            .frame(minHeight: 70, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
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

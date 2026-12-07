import SwiftUI

struct PullRequestPanelComposer: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    @ObservedObject var session: PullRequestActivitySession
    @ObservedObject var draft: PullRequestReviewDraft
    let lifecycle: GitHubPullRequestLifecycle?
    @Binding var reviewing: Bool
    let dismiss: () -> Void
    let refresh: () -> Void

    @State private var permission: GitHubPullRequestActivityTarget?
    @State private var loadError: String?
    @State private var retry = 0

    private var target: GitHubPullRequestActivityTarget? {
        if let current = session.activity(for: details)?.target { return current }
        guard let permission, permission.reference == details.reference, permission.headOID == details.headOID else { return nil }
        return permission
    }

    private struct Request: Equatable {
        let reference: GitHubPullRequestReference
        let head: String
        let activityRevision: Int
        let retry: Int
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestPanelComposer.body")
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if target?.allows(.comment) == true {
                    Picker("Comment mode", selection: $reviewing) {
                        Text("Comment").tag(false)
                        Text("Review").tag(true)
                    }
                    .pickerStyle(.segmented).fixedSize().labelsHidden().disabled(session.busy)
                } else {
                    Text("Comment").t3Font(.callout, weight: .medium)
                }
                Spacer()
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(T3IconButtonStyle(size: 24)).accessibilityLabel("Close")
                    .disabled(session.busy)
            }
            if let error = session.error {
                Text(verbatim: error).foregroundStyle(.red).t3Font(.caption)
            }
            if let target {
                if !target.canDiscuss {
                    Text("Your GitHub account can’t make this change.").foregroundStyle(.secondary)
                } else if reviewing && target.allows(.comment) {
                    PullRequestReviewComposer(reader: reader, details: details, draft: draft, session: session,
                                              target: target, dismiss: dismiss, refresh: refresh)
                } else {
                    PullRequestCommentComposer(reader: reader, details: details, session: session,
                                               lifecycle: lifecycle, target: target, dismiss: dismiss, refresh: refresh)
                }
            } else if let loadError {
                Text(verbatim: loadError).foregroundStyle(.secondary)
                Button("Retry") { retry += 1 }
            } else {
                ProgressView("Checking review permissions…").controlSize(.small)
            }
        }
        .t3Font(.callout)
        .padding(16)
        .frame(width: 384)
        .fixedSize(horizontal: false, vertical: true)
        .t3PopupSurface()
        .task(id: Request(reference: details.reference, head: details.headOID, activityRevision: session.revision, retry: retry)) {
            if let current = session.activity(for: details)?.target {
                permission = current
                return
            }
            loadError = nil
            do {
                let target = try await reader.pullRequestActivityTarget(for: details)
                if !Task.isCancelled { permission = target }
            } catch {
                if !Task.isCancelled {
                    permission = nil
                    loadError = error.localizedDescription
                }
            }
        }
    }
}

import SwiftUI

typealias PullRequestListCloseOperation = @MainActor (PullRequestListCloseTarget) async throws -> Void

struct PullRequestListCloseTarget: Identifiable {
    let reference: GitHubPullRequestReference
    let title: String
    let headOID: String
    let reader: GitHubReader

    var id: GitHubPullRequestReference { reference }
}

struct PullRequestListCloseSelection: Identifiable {
    let id = UUID()
    let targets: [PullRequestListCloseTarget]
    let preselected: Set<GitHubPullRequestReference>
}

struct PullRequestListCloseView: View {
    let selection: PullRequestListCloseSelection
    let close: PullRequestListCloseOperation
    @Environment(\.dismiss) private var dismiss
    @State private var checked: Set<GitHubPullRequestReference> = []
    @State private var failures: [GitHubPullRequestReference: String] = [:]
    @State private var completed: Set<GitHubPullRequestReference> = []
    @State private var running = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestListCloseView.body")
        VStack(alignment: .leading, spacing: 12) {
            Text("Close pull requests on GitHub").t3Font(.headline)
            Text("Choose the pull requests to close, then confirm.").foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(selection.targets) { target in
                        let reference = target.reference
                        VStack(alignment: .leading, spacing: 3) {
                            Toggle(isOn: isChecked(reference)) {
                                Text(verbatim: "\(reference.repository.slug)#\(reference.number) · \(target.title)")
                                    .lineLimit(2)
                            }
                            .disabled(running || completed.contains(reference))
                            if let failure = failures[reference] {
                                Text(failure).foregroundStyle(.red)
                            } else if completed.contains(reference) {
                                Text(GitHubStateFilter.closed.title).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 275)
            HStack {
                if running { ProgressView().controlSize(.small) }
                Spacer()
                Button(completed.isEmpty ? "Cancel" : "Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(running)
                Button("Close selected pull requests", role: .destructive, action: submit)
                    .disabled(running || checked.isEmpty)
            }
        }
        .t3Font(.callout)
        .padding(20)
        .frame(width: 480)
        .interactiveDismissDisabled(running)
        .onAppear { checked = selection.preselected }
    }

    private func isChecked(_ reference: GitHubPullRequestReference) -> Binding<Bool> {
        Binding(get: { checked.contains(reference) }, set: { enabled in
            if enabled { checked.insert(reference) }
            else { checked.remove(reference) }
        })
    }

    private func submit() {
        guard !running else { return }
        let targets = selection.targets.filter { checked.contains($0.id) && !completed.contains($0.id) }
        guard !targets.isEmpty else { return }
        running = true
        Task {
            for target in targets {
                do {
                    try await close(target)
                    completed.insert(target.id)
                    failures.removeValue(forKey: target.id)
                    checked.remove(target.id)
                } catch {
                    failures[target.id] = error.localizedDescription
                }
            }
            running = false
            if failures.isEmpty { dismiss() }
        }
    }
}

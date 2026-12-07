import SwiftUI

struct ThreadLocationView: View {
    let project: Project
    let thread: Conversation
    @ObservedObject var model: WorkspaceModel
    let changeLocation: (ThreadLocationChoice) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var refs: [GitBranchRef]?
    @State private var checkouts: [GitCheckout] = []
    @State private var base = ""
    @State private var branch = ""
    @State private var loading = true
    @State private var error: String?
    @FocusState private var branchFocused: Bool

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadLocationView.body")
        VStack(alignment: .leading, spacing: 14) {
            Text("Thread workspace").t3Font(.title3, weight: .semibold)
            Button {
                choose(.project)
            } label: {
                Label("Use Project Folder", systemImage: "folder")
            }
            .accessibilityIdentifier("use-project-workspace")

            if loading {
                ProgressView().controlSize(.small)
            } else if let refs {
                Divider()
                Text("New worktree").t3Font(.callout, weight: .semibold)
                HStack(spacing: 8) {
                    Text("Base branch")
                    T3Select("Base branch", selection: $base,
                             options: (refs.contains { $0.id == base } ? [] : [
                                 (base, base.isEmpty ? String(localized: "Select ref") : GitBranchRef.displayName(base))
                             ]) + refs.map { ($0.id, $0.name) },
                             width: nil, align: .start, expands: true, verbatim: true)
                        .accessibilityIdentifier("worktree-base")
                }
                TextField("New branch name", text: $branch)
                    .textFieldStyle(.roundedBorder)
                    .focused($branchFocused)
                    .accessibilityIdentifier("worktree-branch")
                Button("Use New Worktree") { choose(.create(branch: branch, base: base)) }
                    .buttonStyle(.borderedProminent)
                    .disabled(base.isEmpty || branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("create-worktree")

                let otherCheckouts = checkouts.filter { $0.path != project.path }
                if !otherCheckouts.isEmpty {
                    Divider()
                    Text("Existing worktrees").t3Font(.callout, weight: .semibold)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(otherCheckouts, id: \.path) { checkout in
                                Button {
                                    choose(.existing(path: checkout.path))
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Label(checkout.branch ?? String(localized: "Detached HEAD"), systemImage: "arrow.triangle.branch")
                                        Text(checkout.path)
                                            .t3Font(.caption, design: .monospaced)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("existing-worktree-\(checkout.path)")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 125)
                }
            } else {
                Text("Git worktrees are available in projects with a Git repository.")
                    .t3Font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let error {
                Text(error).t3Font(.callout).foregroundStyle(.red)
                    .accessibilityIdentifier("workspace-error")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
            }
        }
        .disabled(model.gitMutationInProgress)
        .interactiveDismissDisabled(model.gitMutationInProgress)
        .padding(22)
        .frame(width: 435)
        .t3PopupHost()
        .task {
            let git = GitWorkspace(path: project.path)
            do {
                let branches = try await git.branchRefs()
                let current = try await git.currentBranch()
                checkouts = try await git.worktrees()
                refs = branches
                base = GitBranchRef.defaultWorktreeBase(in: branches, current: current)?.id ?? ""
                branch = ThreadLocation.defaultWorktreeBranch(for: thread.id)
                if case let .newWorktree(savedBranch, savedBase) = thread.workingLocation {
                    branch = savedBranch
                    if !savedBase.isEmpty {
                        base = branches.first { $0.id == savedBase }?.id
                            ?? branches.first { $0.name == savedBase }?.id ?? savedBase
                    }
                }
            } catch {
                refs = nil
            }
            loading = false
        }
        .onChange(of: loading) { _, loading in
            if !loading && refs != nil { branchFocused = true }
        }
    }

    private func choose(_ choice: ThreadLocationChoice) {
        Task {
            do {
                try await changeLocation(choice)
                dismiss()
            } catch let failure {
                error = failure.localizedDescription
            }
        }
    }
}

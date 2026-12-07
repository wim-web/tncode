import SwiftUI

struct PromptLinkView: View {
    @ObservedObject var model: WorkspaceModel
    let review: PromptLinkReview
    let didOpen: () -> Void

    private enum Lookup {
        case idle, searching, found([PromptLinkProject])
    }

    @Environment(\.dismiss) private var dismiss
    @State private var reopening = false
    @State private var lookup = Lookup.idle
    @State private var selection: PromptLinkProject?
    @State private var clone: (ProjectPickerRequest, GhqRemote)?
    @State private var error: String?

    private var alreadyOpened: Bool { review.alreadyOpened && !reopening }
    private var isSearching: Bool { if case .searching = lookup { true } else { false } }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PromptLinkView.body")
        if let reference = review.link.pullRequest {
            PullRequestPromptLinkView(model: model, review: review, reference: reference, didOpen: didOpen)
        } else if let (request, remote) = clone {
            GhqCloneView(remote: remote, loadCatalog: model.ghqCatalog) {
                try await model.openProject(.ghq(remote), request: request)
                didOpen()
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text(alreadyOpened ? "This link is open" : "Review shared prompt")
                    .t3Font(.title3, weight: .semibold)
                    .accessibilityIdentifier("prompt-link-title")
                if let repository = review.link.repository {
                    Text("Repository: \(repository.slug)")
                        .accessibilityIdentifier("prompt-link-repository")
                }
                PromptLinkPreview(link: review.link)
                if review.link.modelHint != nil {
                    Text("If the requested model isn’t configured here, the draft uses the default model.")
                        .foregroundStyle(.secondary)
                }
                if !alreadyOpened, let repository = review.link.repository {
                    repositoryChoices(repository)
                }
                if let error {
                    Text(error)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("prompt-link-action-error")
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { model.promptLinkReview = nil }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("cancel-prompt-link")
                    if alreadyOpened {
                        Button("Open It Again") { reopening = true }
                            .accessibilityIdentifier("reopen-prompt-link")
                    } else {
                        Button("Use without project") { openScratchDraft() }
                            .disabled(model.operationsInProgress || selection != nil)
                            .accessibilityIdentifier("prompt-link-no-project")
                    }
                }
            }
            .padding(20)
            .frame(width: 485)
            .task(id: isSearching) {
                guard isSearching else { return }
                do {
                    lookup = .found(try await model.matchingPromptLinkProjects(for: review))
                } catch {
                    if !Task.isCancelled {
                        self.error = error.localizedDescription
                        lookup = .idle
                    }
                }
            }
            .task(id: selection?.id) {
                guard let selection else { return }
                do {
                    try await model.openPromptLinkDraft(review, in: selection)
                    didOpen()
                    dismiss()
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                    self.selection = nil
                    lookup = .idle
                }
            }
        }
    }

    @ViewBuilder
    private func repositoryChoices(_ repository: GitHubRepository) -> some View {
        let _ = DiagnosticActivity.shared.count("PromptLinkView.repositoryChoices")
        switch lookup {
        case .idle:
            Button("Find Registered Project") {
                error = nil
                lookup = .searching
            }
            .accessibilityIdentifier("prompt-link-find-project")
        case .searching:
            ProgressView("Checking registered projects…").controlSize(.small)
        case let .found(projects):
            if projects.isEmpty {
                Text("No registered project matches this repository.")
                    .accessibilityIdentifier("prompt-link-no-match")
                Button("Clone \(repository.slug)") {
                    do { clone = try model.promptLinkCloneRequest(for: review) }
                    catch { self.error = error.localizedDescription }
                }
                .disabled(model.operationsInProgress || selection != nil)
                .accessibilityIdentifier("prompt-link-clone")
            } else {
                ScrollView {
                    VStack(alignment: .leading) {
                        ForEach(projects) { project in
                            Button { selection = project } label: {
                                VStack(alignment: .leading) {
                                    Text(project.title)
                                    Text(project.path).t3Font(.caption).foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .accessibilityIdentifier("prompt-link-project-\(project.id)")
                        }
                    }
                }
                .frame(maxHeight: 150)
                .disabled(model.operationsInProgress || selection != nil)
            }
        }
    }

    private func openScratchDraft() {
        do {
            try model.openPromptLinkDraft(review)
            didOpen()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct PromptLinkPreview: View {
    let link: PromptLink

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PromptLinkPreview.body")
        if !link.prompt.isEmpty {
            ScrollView {
                Text(verbatim: link.prompt)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("prompt-link-preview")
            }
            .frame(maxHeight: 160)
        }
        if link.removedHiddenCharacters {
            Label("Hidden characters were removed. Review the prompt before sending it.",
                  systemImage: "exclamationmark.triangle")
                .accessibilityIdentifier("prompt-link-hidden-warning")
        }
    }
}

import SwiftUI

struct PullRequestStackView: View {
    let reader: GitHubReader
    let details: GitHubPullRequestDetails
    let refresh: () -> Void
    let refreshRevision: Int
    let compact: Bool
    @Binding private var allowsSinglePullRequestMerge: Bool
    @Environment(\.openWorkspaceContentLink) private var openWorkspaceContentLink
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes
    @State private var load: Load = .loading
    @State private var retry = 0
    @State private var confirmation: Confirmation?
    @State private var running = false
    @State private var feedback: Feedback?

    init(reader: GitHubReader, details: GitHubPullRequestDetails, refresh: @escaping () -> Void,
         allowsSinglePullRequestMerge: Binding<Bool> = .constant(false), refreshRevision: Int = 0, compact: Bool = false) {
        self.reader = reader
        self.details = details
        self.refresh = refresh
        self.refreshRevision = refreshRevision
        self.compact = compact
        _allowsSinglePullRequestMerge = allowsSinglePullRequestMerge
    }

    var body: some View {
        Group {
            switch load {
            case .loading, .absent:
                EmptyView()
            case .failed(let message):
                Button { retry += 1 } label: { LucideIcon(.refreshCw, size: 14) }
                    .buttonStyle(T3IconButtonStyle(size: 24))
                    .help(message)
                    .accessibilityLabel("Retry stack lookup")
                    .accessibilityIdentifier("pr-stack-retry")
            case .found(let stack, let access):
                stackMenu(stack, access: access)
            }
        }
        .task(id: LoadKey(reference: details.reference, directory: reader.directory, head: details.headOID,
                          retry: retry, refreshRevision: refreshRevision)) {
            await discover()
        }
        .confirmationDialog(
            Text(confirmation?.title ?? "Stack action"),
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible,
            presenting: confirmation
        ) { request in
            Button(request.title, role: request.action == .rebase ? .destructive : nil) {
                run(request)
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(verbatim: request.message)
        }
    }

    private func stackMenu(_ stack: GitHubPullRequestStack, access: Access) -> some View {
        Menu {
            Section {
                ForEach(Array(stack.layers.reversed())) { layer in
                    Button {
                        if let reference = GitHubPullRequestReference(repository: stack.reference.repository, number: layer.number) {
                            openWorkspaceContentLink(reference.url)
                        }
                    } label: {
                        let title = layer.title.flatMap { $0.isEmpty ? nil : $0 } ?? layer.headBranch
                        Label {
                            Text(verbatim: "#\(layer.number) \(title) · \(layer.stateLabel)")
                                .t3Font(.callout)
                        } icon: {
                            Image(systemName: layer.number == stack.selected.number ? "checkmark" : icon(for: layer))
                        }
                    }
                    .disabled(layer.number == stack.selected.number || running)
                    .accessibilityIdentifier("pr-stack-layer-\(layer.number)")
                }
            } header: {
                Text("Base branch \(stack.base)")
            }
            if let feedback {
                Text(verbatim: feedback.message).accessibilityIdentifier("pr-stack-result")
            }
            if case .unavailable(let message) = access {
                Text(verbatim: message)
                Button("Retry stack lookup") { retry += 1 }
                    .accessibilityIdentifier("pr-stack-retry")
            }
            if case .available(let access) = access {
                Section {
                    if stack.canMergeLayers && access.canMerge && !access.autoMergeArmed {
                        mergeMenu("Merge stack", stack: stack, methods: access.mergeMethods, action: GitHubStackAction.merge)
                    }
                    if stack.canMergeLayers && access.canEnableAutoMerge {
                        mergeMenu("Auto-merge stack", stack: stack, methods: access.mergeMethods, action: GitHubStackAction.enableAutoMerge)
                    }
                    if stack.selected.state == .open && access.canCancelAutoMerge {
                        Button("Cancel stack auto-merge") { confirm(.cancelAutoMerge, stack: stack) }
                    }
                    if stack.canRebaseLayers && access.canRebase {
                        Button("Rebase stack") { confirm(.rebase, stack: stack) }
                    }
                }
            }
        } label: {
            let palette = T3Palette(colorScheme, themes)
            HStack(spacing: 4) {
                if running {
                    ProgressView().controlSize(.small).accessibilityLabel("Running stack action")
                } else {
                    LucideIcon(access.autoMergeArmed ? .clock : .layers, size: 14)
                }
                if !compact {
                    Text("Stack #\(stack.number) · \(stack.selectedIndex + 1) of \(stack.layers.count)")
                        .t3Font(size: 12, weight: .medium)
                }
                LucideIcon(.chevronDown, size: 11)
            }
            .foregroundStyle(palette.mutedForeground)
            .padding(.horizontal, 5)
            .frame(minHeight: 24)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Stack #\(stack.number) · \(stack.selectedIndex + 1) of \(stack.layers.count)")
        .accessibilityLabel("Stack #\(stack.number) · \(stack.selectedIndex + 1) of \(stack.layers.count)")
        .accessibilityIdentifier("pr-stack-menu")
        .disabled(running)
    }

    @ViewBuilder
    private func mergeMenu(
        _ title: LocalizedStringResource, stack: GitHubPullRequestStack, methods: [GitHubStackMergeMethod],
        action: @escaping (GitHubStackMergeMethod) -> GitHubStackAction
    ) -> some View {
        if methods.count == 1, let method = methods.first {
            Button(title) { confirm(action(method), stack: stack) }
        } else {
            Menu(title) {
                ForEach(methods) { method in
                    Button(method.label) { confirm(action(method), stack: stack) }
                }
            }
        }
    }

    private func icon(for layer: GitHubPullRequestStack.Layer) -> String {
        switch layer.state {
        case .open: layer.isDraft == true ? "circle.dotted" : "circle"
        case .closed: "xmark.circle"
        case .merged: "checkmark.circle"
        case .unknown: "questionmark.circle"
        }
    }

    private func confirm(_ action: GitHubStackAction, stack: GitHubPullRequestStack) {
        confirmation = Confirmation(action: action, stack: stack, shownHead: details.headOID)
    }

    private func run(_ request: Confirmation) {
        guard !running, request.stack.reference == details.reference, request.shownHead == details.headOID else { return }
        confirmation = nil
        running = true
        feedback = nil
        Task {
            do {
                let result = try await reader.runPullRequestStackAction(request.action, stack: request.stack, shownHead: request.shownHead)
                feedback = Feedback(message: result.message, failed: false)
            } catch {
                feedback = Feedback(message: error.localizedDescription, failed: true)
            }
            running = false
            allowsSinglePullRequestMerge = false
            refresh()
        }
    }

    private func discover() async {
        allowsSinglePullRequestMerge = false
        load = .loading
        do {
            guard let stack = try await reader.pullRequestStack(for: details.reference) else {
                guard !Task.isCancelled else { return }
                load = .absent
                allowsSinglePullRequestMerge = true
                return
            }
            guard !Task.isCancelled else { return }
            load = .found(stack, .loading)
            let access = try await reader.pullRequestStackAccess(for: stack, shownHead: details.headOID)
            guard !Task.isCancelled else { return }
            load = .found(stack, .available(access))
        } catch {
            guard !Task.isCancelled else { return }
            if case .found(let stack, _) = load {
                load = .found(stack, .unavailable(error.localizedDescription))
            } else {
                load = .failed(error.localizedDescription)
            }
        }
    }

    private enum Load {
        case loading, absent, found(GitHubPullRequestStack, Access), failed(String)
    }

    private enum Access {
        case loading, available(GitHubStackAccess), unavailable(String)

        var autoMergeArmed: Bool {
            if case .available(let access) = self { return access.autoMergeArmed }
            return false
        }
    }

    private struct LoadKey: Hashable {
        let reference: GitHubPullRequestReference
        let directory: String
        let head: String
        let retry: Int
        let refreshRevision: Int
    }

    private struct Feedback {
        let message: String
        let failed: Bool
    }

    private struct Confirmation {
        let action: GitHubStackAction
        let stack: GitHubPullRequestStack
        let shownHead: String

        var title: LocalizedStringResource {
            switch action {
            case .merge: "Merge stack"
            case .enableAutoMerge: "Auto-merge stack"
            case .cancelAutoMerge: "Cancel stack auto-merge"
            case .rebase: "Rebase stack"
            }
        }

        var message: String {
            let number = stack.selected.number
            let base = stack.base
            let count = stack.mergeLayers.count
            switch action {
            case .merge(let method):
                return String(localized: "Merge through PR #\(number) into \(base) (\(count) open layers) using \(String(localized: method.label)).")
            case .enableAutoMerge(let method):
                return String(localized: "Merge through PR #\(number) into \(base) once GitHub’s requirements are met (\(count) open layers) using \(String(localized: method.label)). This may happen immediately.")
            case .cancelAutoMerge:
                return String(localized: "Cancel the stack auto-merge request on PR #\(number).")
            case .rebase:
                return String(localized: "Rebase \(stack.rebaseLayers.count) remote branches onto \(base), starting at the bottom layer. This rewrites branch history. If a layer fails, earlier branch updates remain on GitHub.")
            }
        }
    }
}

private extension GitHubStackActionResult {
    var message: String {
        switch self {
        case .merged: String(localized: "GitHub merged the selected stack layers.")
        case .enqueued: String(localized: "GitHub added the selected stack layers to its merge queue.")
        case .autoMergeEnabled: String(localized: "Stack auto-merge enabled")
        case .autoMergeCancelled: String(localized: "Stack auto-merge cancelled.")
        case .rebased: String(localized: "Stack rebase completed.")
        }
    }
}

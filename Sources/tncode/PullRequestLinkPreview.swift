import SwiftUI

@MainActor
struct PullRequestLinkActions {
    let openWorkspace: (URL) -> Void
    let openExternal: (URL) -> Void
    let copy: (URL) -> Void
    let preview: (GitHubPullRequestReference) async throws -> GitHubPullRequestPreview?
    private(set) var typography = T3Typography()
    private(set) var themes = T3ThemeChoice()

    init(openWorkspace: @escaping (URL) -> Void, openExternal: @escaping (URL) -> Void,
         copy: @escaping (URL) -> Void,
         preview: @escaping (GitHubPullRequestReference) async throws -> GitHubPullRequestPreview?) {
        self.openWorkspace = openWorkspace
        self.openExternal = openExternal
        self.copy = copy
        self.preview = preview
    }

    init(environment: EnvironmentValues, pasteboard: NSPasteboard) {
        let openURL = environment.openURL
        self.init(openWorkspace: environment.openWorkspaceContentLink, openExternal: { openURL($0) },
                  copy: { url in
                      pasteboard.clearContents()
                      pasteboard.setString(url.absoluteString, forType: .string)
                  }, preview: { [weak workspace = environment.pullRequestWorkspace] reference in
                      guard let workspace, let scope = workspace.gitHubScope, scope.canReadRepository,
                            workspace.project?.isScratch != true else { return nil }
                      let revision = workspace.threadSelectionRevision
                      let preview = try await workspace.gitHubReader(in: scope).pullRequestPreview(for: reference)
                      guard workspace.gitHubScope == scope, workspace.threadSelectionRevision == revision else { return nil }
                      return preview
                  })
        typography = environment.t3Typography
        themes = environment.t3Themes
    }

    func open(_ url: URL, in destination: PullRequestChatLink.Destination) {
        switch destination {
        case .workspace: openWorkspace(url)
        case .external: openExternal(url)
        }
    }
}

@MainActor
final class PullRequestHoverIntent {
    private var task: Task<Void, Never>?

    @discardableResult
    func begin(_ link: PullRequestChatLink, actions: PullRequestLinkActions, delay: Duration = .milliseconds(350),
               show: @escaping (GitHubPullRequestPreview) -> Void) -> Task<Void, Never> {
        cancel()
        let pending = Task {
            do {
                try await Task.sleep(for: delay)
                try Task.checkCancellation()
                guard let preview = try await actions.preview(link.reference) else { return }
                try Task.checkCancellation()
                show(preview)
            } catch {
                // Opening or copying the URL is independent of the checkout and CLI.
            }
        }
        task = pending
        return pending
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    deinit { task?.cancel() }
}

struct PullRequestLinkPreview: View {
    let reference: GitHubPullRequestReference
    let preview: GitHubPullRequestPreview

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestLinkPreview.body")
        let palette = T3Palette(colorScheme, themes)
        let pullRequest = preview.pullRequest
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: "\(reference.repository.slug) #\(reference.number)")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: pullRequest.stateLabel).fixedSize()
            }
            .t3Font(size: 11)
            .foregroundStyle(palette.mutedForeground)

            Text(verbatim: pullRequest.title)
                .t3Font(size: 14, weight: .semibold)
                .foregroundStyle(palette.foreground)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                if let login = pullRequest.author?.login { Text(verbatim: "@\(login)").lineLimit(1) }
                Text(preview.createdAt, style: .relative)
            }
            .t3Font(size: 11)
            .foregroundStyle(palette.mutedForeground)
        }
        .padding(12)
        .frame(width: 300, alignment: .leading)
    }
}

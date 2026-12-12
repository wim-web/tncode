import SwiftUI

struct ChatMarkdownImageReference: Equatable, Sendable {
    enum Source: Equatable, Sendable {
        case workspace(path: String)
        case web(URL)
    }

    let source: Source?
    let alt: String
    let link: URL?
    private let fileName: String

    init(destination: URL, alt: String, link: URL?) {
        self.alt = alt
        self.link = link
        fileName = destination.lastPathComponent
        if let webURL = PullRequestMarkdownMedia.webURL(destination) {
            source = .web(PullRequestMarkdownMedia.fetchURL(for: webURL))
        } else if let parts = URLComponents(url: destination, resolvingAgainstBaseURL: false),
                  parts.user == nil, parts.password == nil, parts.port == nil, !parts.path.isEmpty,
                  (parts.scheme == nil && parts.host == nil)
                    || (parts.scheme?.lowercased() == "file" && parts.path.hasPrefix("/")
                        && ["", "localhost"].contains(parts.host?.lowercased() ?? "")) {
            source = .workspace(path: parts.path)
        } else {
            source = nil
        }
    }

    var label: String {
        if !alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return alt }
        return fileName.isEmpty ? String(localized: "Image") : fileName
    }

    func load(in directory: String?) async -> CGImage? {
        switch source {
        case .workspace(let path):
            guard let directory, directory.hasPrefix("/") else { return nil }
            return try? await loadWorkspaceFiles {
                try WorkspaceFiles(directory: directory).imageBitmap(at: path, maximumEdge: 2048)
            }
        case .web(let url):
            return await PullRequestMarkdownImage.load(url, repository: nil, reader: nil)
        case nil:
            return nil
        }
    }
}

struct ChatMarkdownImagePreview: View {
    let reference: ChatMarkdownImageReference
    var altText: SelectableTranscriptText? = nil
    @Environment(\.chatVisualizationDirectory) private var directory
    @Environment(\.openURL) private var openURL
    @Environment(\.openWorkspaceFile) private var openWorkspaceFile
    @State private var state: LoadState = .loading

    private enum LoadState {
        case loading
        case loaded(CGImage)
        case unavailable
    }

    private struct Request: Equatable {
        let source: ChatMarkdownImageReference.Source?
        let directory: String?
    }

    var body: some View {
        Group {
            switch state {
            case .loading:
                placeholder("Loading image…")
            case .loaded(let image):
                if let link = reference.link {
                    Button {
                        let external = NSEvent.modifierFlags.contains(.command)
                        ChatFileLink.open(link, directory: directory,
                                          openInWorkspace: { !external && openWorkspaceFile?($0) == true }) { openURL($0) }
                    } label: { imageView(image) }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(.isLink)
                } else {
                    imageView(image)
                }
            case .unavailable:
                placeholder("Image unavailable")
            }
        }
        .task(id: Request(source: reference.source, directory: directory)) {
            state = .loading
            let image = await reference.load(in: directory)
            guard !Task.isCancelled else { return }
            state = image.map(LoadState.loaded) ?? .unavailable
        }
    }

    private func imageView(_ image: CGImage) -> some View {
        let scale = min(1, 640 / CGFloat(image.width), 480 / CGFloat(image.height))
        return Image(image, scale: 1, label: Text(verbatim: reference.label))
            .resizable()
            .scaledToFit()
            .frame(maxWidth: CGFloat(image.width) * scale, maxHeight: CGFloat(image.height) * scale)
            .accessibilityIdentifier("chat-markdown-image")
    }

    private func placeholder(_ status: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let altText {
                altText.fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: reference.label)
                    .t3Font(size: T3Type.body)
            }
            Label(status, systemImage: "photo")
                .t3Font(size: 12)
                .foregroundStyle(.secondary)
        }
    }
}

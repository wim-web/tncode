import ImageIO
import SwiftUI

struct PullRequestMarkdownRevision: Sendable {
    let repository: GitHubRepository
    let commit: String

    init?(repository: GitHubRepository?, commit: String) {
        guard let repository, commit.wholeMatch(of: #/[a-fA-F0-9]{40}/#) != nil else { return nil }
        self.repository = repository
        self.commit = commit
    }

    func mediaURL(_ destination: URL) -> URL? {
        guard let relative = URLComponents(url: destination, resolvingAgainstBaseURL: false),
              relative.scheme == nil, relative.host == nil, !relative.path.isEmpty,
              !relative.path.hasPrefix("/"), !relative.path.contains("\\"),
              !relative.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        var path: [Substring] = []
        for component in relative.path.split(separator: "/") {
            switch component {
            case ".": continue
            case "..":
                guard !path.isEmpty else { return nil }
                path.removeLast()
            default: path.append(component)
            }
        }
        guard !path.isEmpty else { return nil }
        var raw = URLComponents()
        raw.scheme = "https"
        raw.host = "raw.githubusercontent.com"
        raw.path = "/\(repository.slug)/\(commit)/" + path.joined(separator: "/")
        raw.fragment = relative.fragment
        return raw.url
    }
}

extension GitHubPullRequestDetails {
    var markdownRevision: PullRequestMarkdownRevision? {
        PullRequestMarkdownRevision(repository: headRepository, commit: headOID)
    }
}

enum PullRequestMarkdownImage {
    static func load(_ url: URL, repository: GitHubRepository?, reader: GitHubReader?) async -> CGImage? {
        await PullRequestMarkdownMedia.shared.load(url, repository: repository, kind: .image) {
            try? await reader?.githubComToken()
        }.flatMap(decode)
    }

    static func decode(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    }
}

struct PullRequestMarkdownInline: View {
    let value: AttributedString
    var expandsImages = false
    var repository: GitHubRepository? = nil
    var reader: GitHubReader? = nil
    @Environment(\.t3Typography) private var typography
    @State private var loaded: [URL: CGImage] = [:]
    @State private var unavailable: Set<URL> = []

    private var urls: Set<URL> { Set(value.runs.compactMap(\.imageURL)) }

    var body: some View {
        Group {
            if value.runs.count == 1, let run = value.runs.first,
               let video = run[PullRequestMarkdownVideoAttribute.self], expandsImages {
                PullRequestMarkdownVideoView(video: video, repository: repository, reader: reader).id(video)
            } else if expandsImages, value.runs.count == 1, let run = value.runs.first, let url = run.imageURL {
                let alt = String(value.characters)
                if let image = loaded[url] {
                    Link(destination: run.link ?? url) {
                        Image(image, scale: 1, label: Text(verbatim: alt))
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: min(640, CGFloat(image.width)), maxHeight: 480)
                    }
                    .buttonStyle(.plain)
                    .help(alt)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(unavailable.contains(url) ? "Image unavailable" : "Loading image…")
                            .foregroundStyle(.secondary)
                        inlineText
                    }
                }
            } else {
                inlineText
            }
        }
        .task(id: urls) { await loadImages() }
    }

    private var inlineText: Text {
        value.runs.reduce(Text("")) { result, run in
            var part = AttributedString(value[run.range])
            if let url = run.imageURL, let image = loaded[url] {
                let alt = String(part.characters)
                let scale = max(1, CGFloat(image.height) / (14 * typography.scale), CGFloat(image.width) / 160)
                let size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
                let icon = NSImage(cgImage: image, size: size)
                icon.accessibilityDescription = alt
                return result + Text(Image(nsImage: icon))
            }
            part.imageURL = nil
            part[PullRequestMarkdownVideoAttribute.self] = nil
            if run.inlinePresentationIntent?.contains(.code) == true {
                part.font = typography.codeFont()
            }
            if run.inlinePresentationIntent?.contains(.strikethrough) == true {
                part.strikethroughStyle = .single
            }
            return result + Text(part)
        }
    }

    @MainActor
    private func loadImages() async {
        let urls = self.urls
        loaded = loaded.filter { urls.contains($0.key) }
        unavailable = unavailable.intersection(urls)
        for url in urls where loaded[url] == nil && !unavailable.contains(url) {
            guard !Task.isCancelled else { return }
            let image = await PullRequestMarkdownImage.load(url, repository: repository, reader: reader)
            guard !Task.isCancelled else { return }
            if let image {
                loaded[url] = image
            } else {
                unavailable.insert(url)
            }
        }
    }
}

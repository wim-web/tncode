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

    func imageURL(_ destination: URL) -> URL? {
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

struct PullRequestMarkdownImage {
    static func webURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }

    static func resolve(_ destination: URL, baseURL: URL, revision: PullRequestMarkdownRevision?) -> URL? {
        if destination.scheme != nil {
            return webURL(destination)
        }
        if destination.relativeString.hasPrefix("/") {
            guard let absolute = URL(string: destination.relativeString, relativeTo: baseURL)?.absoluteURL else { return nil }
            return webURL(absolute)
        }
        return revision?.imageURL(destination)
    }

    static func fetchURL(for url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme == "https",
              let host = parts.host?.lowercased(), ["github.com", "www.github.com"].contains(host), parts.port == nil,
              let file = parts.percentEncodedPath.wholeMatch(of: #/\/([^\/]+)\/([^\/]+)\/(?:blob|raw)\/(.+)/#),
              let repository = GitHubRepository(owner: file.1, name: file.2) else { return url }
        parts.host = "raw.githubusercontent.com"
        parts.percentEncodedPath = "/\(repository.slug)/\(file.3)"
        return parts.url ?? url
    }

    static func isImageLink(_ url: URL) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "avif", "heic", "heif", "svg"].contains(url.pathExtension.lowercased())
    }

    private static func supportsAuthentication(_ url: URL) -> Bool {
        guard webURL(url) != nil, url.scheme == "https", url.port == nil else { return false }
        switch url.host?.lowercased() {
        case "raw.githubusercontent.com":
            return url.path.wholeMatch(of: #/\/[^\/]+\/[^\/]+\/[^\/]+\/.+/#) != nil
        case "github.com":
            return url.path.wholeMatch(of: #/\/(?:user-attachments\/assets\/[a-zA-Z0-9_-]+|[^\/]+\/[^\/]+\/assets\/[0-9]+\/[a-zA-Z0-9_-]+)/#) != nil
        default:
            return false
        }
    }

    static func request(for url: URL, token: String? = nil) -> URLRequest? {
        guard webURL(url) != nil else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        if let token, supportsAuthentication(url) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func redirect(to url: URL, from origin: URL?) -> URLRequest? {
        guard origin?.scheme?.lowercased() != "https" || url.scheme?.lowercased() == "https" else { return nil }
        return request(for: url)
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url.flatMap { PullRequestMarkdownImage.redirect(to: $0, from: response.url) })
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 40
        return URLSession(configuration: configuration, delegate: Redirects(), delegateQueue: nil)
    }()

    static func load(_ url: URL, reader: GitHubReader?) async -> CGImage? {
        guard let anonymous = request(for: url) else { return nil }
        if let image = await load(anonymous) { return image }
        guard !Task.isCancelled, supportsAuthentication(url),
              let reader, let token = try? await reader.githubComToken(),
              let authenticated = request(for: url, token: token) else { return nil }
        return await load(authenticated)
    }

    private static func load(_ request: URLRequest) async -> CGImage? {
        let limit = 12 * 1024 * 1024
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  response.expectedContentLength <= limit else { return nil }
            var data = Data()
            if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
            for try await byte in bytes {
                guard data.count < limit else { return nil }
                data.append(byte)
            }
            return decode(data)
        } catch {
            return nil
        }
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
    var reader: GitHubReader? = nil
    @Environment(\.t3Typography) private var typography
    @State private var loaded: [URL: CGImage] = [:]

    private var urls: Set<URL> { Set(value.runs.compactMap(\.imageURL)) }

    var body: some View {
        Group {
            if expandsImages, value.runs.count == 1, let run = value.runs.first,
               let url = run.imageURL, let image = loaded[url] {
                let alt = String(value.characters)
                Link(destination: run.link ?? url) {
                    Image(image, scale: 1, label: Text(verbatim: alt))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: min(640, CGFloat(image.width)), maxHeight: 480)
                }
                .buttonStyle(.plain)
                .help(alt)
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
        for url in urls where loaded[url] == nil {
            guard !Task.isCancelled else { return }
            if let image = await PullRequestMarkdownImage.load(url, reader: reader), !Task.isCancelled {
                loaded[url] = image
            }
        }
    }
}

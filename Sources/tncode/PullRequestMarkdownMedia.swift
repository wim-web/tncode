import Foundation
import os

struct PullRequestMarkdownMedia {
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
        return revision?.mediaURL(destination)
    }

    static func fetchURL(for url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), ["github.com", "www.github.com"].contains(host), parts.port == nil
        else { return url }
        if isUserAttachment(url) || legacyAttachmentRepository(url) != nil {
            parts.host = "github.com"
            return parts.url ?? url
        }
        guard let file = parts.percentEncodedPath.wholeMatch(of: #/\/([^\/]+)\/([^\/]+)\/(?:blob|raw)\/(.+)/#),
              let repository = GitHubRepository(owner: file.1, name: file.2) else { return url }
        parts.host = "raw.githubusercontent.com"
        parts.percentEncodedPath = "/\(repository.slug)/\(file.3)"
        return parts.url ?? url
    }

    static func isVideoLink(_ url: URL) -> Bool {
        ["mp4", "webm", "mov", "m4v", "ogv"].contains(url.pathExtension.lowercased())
            || (["github.com", "www.github.com"].contains(githubHost(url) ?? "") && isUserAttachment(url))
    }

    static func isImageLink(_ url: URL) -> Bool {
        ["png", "jpg", "jpeg", "gif", "webp", "avif", "heic", "heif", "svg"].contains(url.pathExtension.lowercased())
    }

    enum Kind {
        case image, video

        var byteLimit: Int {
            switch self {
            case .image: 12 * 1024 * 1024
            case .video: 64 * 1024 * 1024
            }
        }

        func accepts(_ mimeType: String) -> Bool {
            mimeType.isEmpty || mimeType == "application/octet-stream"
                || (self == .image && mimeType.hasPrefix("image/"))
                || (self == .video && (mimeType.hasPrefix("video/") || mimeType == "application/mp4"))
        }
    }

    private enum Body {
        case media(Data)
        case plainText(Data)
        case html
    }

    let session: URLSession

    static let shared: Self = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 40
        return Self(session: URLSession(configuration: configuration))
    }()

    private static func githubHost(_ url: URL) -> String? {
        guard webURL(url) != nil, url.scheme?.lowercased() == "https", url.port == nil else { return nil }
        return url.host?.lowercased()
    }

    private static func isUserAttachment(_ url: URL) -> Bool {
        url.path.wholeMatch(of: #/\/user-attachments\/assets\/[a-zA-Z0-9_-]+/#) != nil
    }

    private static func legacyAttachmentRepository(_ url: URL) -> GitHubRepository? {
        guard let path = url.path.wholeMatch(of: #/\/([^\/]+)\/([^\/]+)\/assets\/[0-9]+\/[a-zA-Z0-9_-]+/#)
        else { return nil }
        return GitHubRepository(owner: path.1, name: path.2)
    }

    private static func rawParts(_ url: URL) -> URLComponents? {
        guard githubHost(url) == "raw.githubusercontent.com",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.percentEncodedPath.wholeMatch(of: #/\/[^\/]+\/[^\/]+\/[^\/]+\/.+/#) != nil else { return nil }
        return parts
    }

    private static func supportsAuthentication(_ url: URL) -> Bool {
        switch githubHost(url) {
        case "raw.githubusercontent.com":
            return rawParts(url) != nil
        case "media.githubusercontent.com":
            return url.path.wholeMatch(of: #/\/media\/[^\/]+\/[^\/]+\/[^\/]+\/.+/#) != nil
        case "github.com":
            return isUserAttachment(url) || legacyAttachmentRepository(url) != nil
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

    private final class Redirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let remaining: OSAllocatedUnfairLock<Int>

        init(limit: Int) {
            remaining = OSAllocatedUnfairLock(initialState: limit)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            let allowed = remaining.withLock { count in
                guard count > 0 else { return false }
                count -= 1
                return true
            }
            completionHandler(allowed ? request.url.flatMap { PullRequestMarkdownMedia.redirect(to: $0, from: response.url) } : nil)
        }
    }

    func load(_ url: URL, repository: GitHubRepository?, kind: Kind,
              token: () async -> String?) async -> Data? {
        if case .media(let data) = await fetchMedia(url, kind: kind, token: nil) { return data }
        guard !Task.isCancelled, Self.supportsAuthentication(url), let token = await token() else { return nil }
        switch await fetchMedia(url, kind: kind, token: token) {
        case .media(let data):
            return data
        case .html:
            guard Self.githubHost(url) == "github.com",
                  let context = Self.legacyAttachmentRepository(url) ?? (Self.isUserAttachment(url) ? repository : nil),
                  let signed = await signedUploadURL(url, repository: context, token: token),
                  case .media(let data) = await fetchMedia(signed, kind: kind, token: nil) else { return nil }
            return data
        default:
            return nil
        }
    }

    private func fetchMedia(_ url: URL, kind: Kind, token: String?) async -> Body? {
        guard let request = Self.request(for: url, token: token) else { return nil }
        let body = await fetch(request, kind: kind)
        guard case .plainText(let data) = body,
              data.starts(with: "version https://git-lfs.github.com/spec/v1".utf8),
              var parts = Self.rawParts(url) else { return body }
        parts.host = "media.githubusercontent.com"
        parts.percentEncodedPath = "/media" + parts.percentEncodedPath
        guard let lfs = parts.url, let request = Self.request(for: lfs, token: token),
              case .media(let media) = await fetch(request, kind: kind) else { return nil }
        return .media(media)
    }

    private func fetch(_ request: URLRequest, kind: Kind) async -> Body? {
        do {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: request, delegate: Redirects(limit: 3))
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { return nil }
            let mimeType = response.mimeType?.lowercased() ?? ""
            if mimeType == "text/html" { return .html }
            guard http.statusCode == 200 else { return nil }
            if mimeType == "text/plain", request.url.flatMap(Self.rawParts) != nil {
                return try await Self.read(bytes, response: response, limit: 4 * 1024).map(Body.plainText)
            }
            guard kind.accepts(mimeType) else { return nil }
            return try await Self.read(bytes, response: response, limit: kind.byteLimit).map(Body.media)
        } catch {
            return nil
        }
    }

    private func signedUploadURL(_ url: URL, repository: GitHubRepository, token: String) async -> URL? {
        guard var upload = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        upload.query = nil
        upload.fragment = nil
        guard let canonical = upload.url else { return nil }
        var request = URLRequest(url: URL(string: "https://api.github.com/markdown")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONEncoder().encode([
            "text": "![](\(canonical.absoluteString))", "mode": "gfm", "context": repository.slug
        ])
        do {
            try Task.checkCancellation()
            let (bytes, response) = try await session.bytes(for: request, delegate: Redirects(limit: 0))
            defer { bytes.task.cancel() }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let data = try await Self.read(bytes, response: response, limit: 256 * 1024) else { return nil }
            return PullRequestMarkdownHTML.signedUploadURL(in: String(decoding: data, as: UTF8.self))
        } catch {
            return nil
        }
    }

    private static func read(_ bytes: URLSession.AsyncBytes, response: URLResponse, limit: Int) async throws -> Data? {
        guard response.expectedContentLength <= limit else { return nil }
        var data = Data()
        if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < limit else { return nil }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }
}

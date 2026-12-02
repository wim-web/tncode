import AVFoundation
import XCTest
import os
@testable import tncode

final class PullRequestMarkdownMediaTests: XCTestCase {
    private let base = URL(string: "https://github.com/base/project/pull/21")!

    func testVideoLinksRenderOnlyOnTheirOwnLineAndKeepTheirOriginalDestination() throws {
        let content = """
        Compare these clips
        <https://github.com/user-attachments/assets/fixture-clip>
        [**Before** [preview]](https://github.com/fork/project/blob/main/Before%20change.mp4)
        After #24

        See [another clip](https://cdn.example.test/demo.mov) for context.

        `https://github.com/user-attachments/assets/hidden`

        ```html
        <video src="https://cdn.example.test/hidden.mp4"></video>
        ```
        """
        let blocks = PullRequestMarkdownBlock.parse(content, baseURL: base)
        let videos = videos(in: blocks)
        XCTAssertEqual(videos.map(\.label), ["Pull request video", "Before [preview]"])
        XCTAssertEqual(videos.flatMap(\.sources).map(\.absoluteString), [
            "https://github.com/user-attachments/assets/fixture-clip",
            "https://raw.githubusercontent.com/fork/project/main/Before%20change.mp4"
        ])
        XCTAssertEqual(videos.dropFirst().first?.original?.absoluteString, "https://github.com/fork/project/blob/main/Before%20change.mp4")
        let paragraphs = paragraphs(in: blocks)
        XCTAssertTrue(paragraphs.contains { text in
            String(text.characters) == "After #24" &&
                text.runs.contains { $0.link?.absoluteString == "https://github.com/base/project/issues/24" }
        })
        XCTAssertTrue(paragraphs.contains { text in
            String(text.characters) == "See another clip for context." &&
                text.runs.contains { $0.link?.absoluteString == "https://cdn.example.test/demo.mov" }
        })
    }

    func testHTMLMakesNativeMediaUsingOnlyAllowedAttributesAndVerifiedHeadPaths() throws {
        let sha = String(repeating: "ab", count: 20)
        let fork = try XCTUnwrap(GitHubRepository(nameWithOwner: "fork/project"))
        let revision = try XCTUnwrap(PullRequestMarkdownRevision(repository: fork, commit: sha))
        let body = """
        <picture>
          <source media="(prefers-color-scheme: dark)" srcset="doc/dark.webp 1x, ignored.webp 2x">
          <source media="(prefers-color-scheme: light)" srcset="doc/light.webp">
          <img src="default.png" alt="A &amp; B" onerror="ignored()">
        </picture>

        [<img alt="Badge" src=https://cdn.example.test/badge.png>](https://example.test/details)

        > <video autoplay title="Demo">
        >   <source src="file:///hidden.mp4">
        >   <source src="./media/demo.mp4" type="video/mp4">
        >   <source src="https://cdn.example.test/demo.webm?first=1&amp;second=2">
        > </video>

        <video src="javascript:alert(1)"></video>

        <img alt="Can't load" src="data:image/png;base64,eA==">

        <!-- <img alt="Hidden" src="https://cdn.example.test/hidden.png"> -->

        <script><img src="https://cdn.example.test/hidden.png"></script>

        Inline <video>`<source src='https://cdn.example.test/hidden.mp4'>`</video> text.
        """
        let blocks = PullRequestMarkdownBlock.parse(body, baseURL: base, revision: revision, dark: true)
        let images = paragraphs(in: blocks).flatMap { text in
            text.runs.compactMap { run in run.imageURL.map { (String(text[run.range].characters), $0, run.link) } }
        }
        XCTAssertEqual(images.map(\.0), ["A & B", "Badge"])
        XCTAssertEqual(images.map { $0.1.absoluteString }, [
            "https://raw.githubusercontent.com/fork/project/\(sha)/doc/dark.webp",
            "https://cdn.example.test/badge.png"
        ])
        XCTAssertEqual(images.dropFirst().first?.2?.absoluteString, "https://example.test/details")
        let light = PullRequestMarkdownBlock.parse(body, baseURL: base, revision: revision)
        XCTAssertEqual(paragraphs(in: light).first?.runs.first?.imageURL?.lastPathComponent, "light.webp")
        XCTAssertEqual(videos(in: blocks).map(\.label), ["Demo", "Pull request video"])
        XCTAssertEqual(videos(in: blocks).first?.sources.map(\.absoluteString), [
            "https://raw.githubusercontent.com/fork/project/\(sha)/media/demo.mp4",
            "https://cdn.example.test/demo.webm?first=1&second=2"
        ])
        let unavailable = try XCTUnwrap(videos(in: blocks).dropFirst().first)
        XCTAssertTrue(unavailable.sources.isEmpty)
        XCTAssertNil(unavailable.original)
        XCTAssertTrue(paragraphs(in: blocks).contains { String($0.characters) == "Can't load" && $0.runs.first?.link == nil })
        XCTAssertTrue(blocks.contains { block in
            guard case .paragraph(let text) = block.kind else { return false }
            return text.runs.first?[PullRequestMarkdownVideoAttribute.self]?.label == "Demo" && block.quoteDepth == 1
        })
    }

    func testMultilineVideoKeepsTheFollowingParagraph() {
        let blocks = PullRequestMarkdownBlock.parse("""
        <video
         controls>
          <source src="https://media.example.test/demo.mp4">
        </video>
        After #25
        """, baseURL: base)
        XCTAssertEqual(videos(in: blocks).first?.sources.first?.absoluteString, "https://media.example.test/demo.mp4")
        XCTAssertEqual(paragraphs(in: blocks).last?.runs.last?.link?.absoluteString, "https://github.com/base/project/issues/25")
    }

    func testLFSPointerLoadsTheNativeClipFromTheGitHubMediaHost() async throws {
        let clip = try videoFixture()
        let raw = URL(string: "https://raw.githubusercontent.com/fork/project/head/clip.mp4")!
        let lfs = URL(string: "https://media.githubusercontent.com/media/fork/project/head/clip.mp4")!
        let pointer = "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: "a", count: 64))\nsize \(clip.count)\n"
        let result = await load(raw, kind: .video) { request in
            switch request.url {
            case raw:
                return .init(type: "text/plain", data: Data(pointer.utf8))
            case lfs:
                let auth = request.value(forHTTPHeaderField: "Authorization")
                return auth == "Bearer media-fixture" ? .init(type: "video/mp4", data: clip) : .init(status: 404)
            default:
                return nil
            }
        }
        let video = try PullRequestLocalVideo(data: XCTUnwrap(result))
        let playable = try await video.asset.load(.isPlayable)
        let tracks = try await video.asset.loadTracks(withMediaType: .video)
        XCTAssertTrue(playable)
        XCTAssertEqual(tracks.count, 1)
        XCTAssertTrue(video.asset.url.isFileURL)
        XCTAssertThrowsError(try PullRequestLocalVideo(data: Data("#EXTM3U\nhttps://fixture.test/clip.mp4".utf8)))
    }

    func testGitHubSAMLUsesPullRequestContextAndFetchesSignedMediaAnonymously() async throws {
        let clip = try videoFixture()
        let upload = URL(string: "https://github.com/user-attachments/assets/fixture")!
        let api = URL(string: "https://api.github.com/markdown")!
        let signed = URL(string: "https://private-user-images.githubusercontent.com/1/fixture.mp4?jwt=fixture&download=yes")!
        let expectedContext = try XCTUnwrap(GitHubRepository(nameWithOwner: "base/project"))
        let result = await load(upload, kind: .video, repository: expectedContext) { request in
            switch request.url {
            case upload:
                return .init(type: "text/html", data: Data("<html>Sign in to the organization</html>".utf8))
            case api:
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer media-fixture")
                let body = request.httpBody ?? request.httpBodyStream.flatMap(Self.read)
                let fields = body.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
                XCTAssertEqual(fields, ["text": "![](\(upload.absoluteString))", "mode": "gfm", "context": "base/project"])
                return .init(type: "text/html", data: Data("""
                <img src="https://private-user-images.githubusercontent.com.example.test/1/fixture.mp4?jwt=fixture">
                <img src="https://private-user-images.githubusercontent.com/1/fixture.mp4">
                <img src="https://private-user-images.githubusercontent.com/1/fixture.mp4?jwt=fixture&amp;download=yes">
                """.utf8))
            case signed:
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                return .init(type: "video/mp4", data: clip)
            default:
                return nil
            }
        }
        XCTAssertEqual(result, clip)
    }

    func testOversizedAndHTMLResponsesDoNotBecomeVideo() async {
        let external = URL(string: "https://cdn.example.test/clip.mp4")!
        let oversized = await load(external, kind: .video) { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return .init(type: "video/mp4", advertisedLength: 65 * 1024 * 1024, data: Data("not a video".utf8))
        }
        XCTAssertNil(oversized)
        let html = await load(external, kind: .video) { _ in
            .init(type: "text/html", data: Data("<video src='https://elsewhere.example.test/clip.mp4'>".utf8))
        }
        XCTAssertNil(html)
    }

    private func paragraphs(in blocks: [PullRequestMarkdownBlock]) -> [AttributedString] {
        blocks.compactMap {
            guard case .paragraph(let text) = $0.kind else { return nil }
            return text
        }
    }

    private func videos(in blocks: [PullRequestMarkdownBlock]) -> [PullRequestMarkdownVideo] {
        paragraphs(in: blocks).compactMap { text in
            guard text.runs.count == 1 else { return nil }
            return text.runs.first?[PullRequestMarkdownVideoAttribute.self]
        }
    }

    private func videoFixture() throws -> Data {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/fixtures/github-markdown-media")
        return try Data(contentsOf: fixtures.appendingPathComponent("clip.mp4"))
    }

    private func load(
        _ url: URL, kind: PullRequestMarkdownMedia.Kind, repository: GitHubRepository? = nil,
        exchange: @escaping MediaProtocol.Exchange
    ) async -> Data? {
        MediaProtocol.exchange.withLock { $0 = exchange }
        defer { MediaProtocol.exchange.withLock { $0 = nil } }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MediaProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        return await PullRequestMarkdownMedia(session: session)
            .load(url, repository: repository, kind: kind) { "media-fixture" }
    }

    private static func read(_ stream: InputStream) -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        stream.open()
        defer { stream.close() }
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { return result }
            result.append(contentsOf: buffer.prefix(count))
        }
    }
}

private final class MediaProtocol: URLProtocol {
    struct Response {
        var status = 200
        var type = "text/plain"
        var advertisedLength: Int? = nil
        var data = Data()
    }

    typealias Exchange = @Sendable (URLRequest) -> Response?
    static let exchange = OSAllocatedUnfairLock<Exchange?>(initialState: nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let handler = Self.exchange.withLock { $0 }
        guard let url = request.url, let reply = handler?(request) else {
            XCTFail("Unexpected request to \(request.url?.host ?? "unknown host")")
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": reply.type,
            "Content-Length": String(reply.advertisedLength ?? reply.data.count)
        ])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

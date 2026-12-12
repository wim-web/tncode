import Foundation
import XCTest
@testable import tncode

final class ChatMarkdownImageTests: XCTestCase {
    func testImageLinksInComparisonTablesCanBePreviewedAlongsideEmbeddedImages() {
        let markdown = #"""
        | One | Two | Three |
        | --- | --- | --- |
        | [①](one%20picture.png) | ![②](two.jpg) | [③](file:///tmp/three.webp) |

        [Download](all.zip) [Website](https://example.com/image.png) `[code](code.png)`

        ```
        [sample](hidden.jpg)
        ```
        """#
        XCTAssertEqual(ChatMarkdownBlock.imageReferences(in: markdown).map(\.source), [.workspace(path: "two.jpg")])
        XCTAssertEqual(ChatMarkdownBlock.imageReferences(in: markdown, includingLocalLinks: true).map(\.source),
                       [.workspace(path: "one picture.png"), .workspace(path: "two.jpg"), .workspace(path: "/tmp/three.webp")])
    }

    func testImagesArePlacedBetweenSelectableMarkdownRuns() throws {
        let markdown = "**前半** 👩🏽‍💻 ![Chart](plots/chart.png) [後半](https://example.com)"
        let parts = ChatMarkdownInlinePart.parts(in: markdown)
        XCTAssertEqual(parts.count, 3)
        guard case .text(let before) = parts.first?.content,
              case .image(let reference, _) = parts.dropFirst().first?.content,
              case .text(let after) = parts.last?.content else {
            return XCTFail("Expected prose, image and prose in source order")
        }
        XCTAssertEqual(String(before.characters), "前半 👩🏽‍💻 ")
        XCTAssertEqual(before.runs.first?.inlinePresentationIntent, .stronglyEmphasized)
        XCTAssertEqual(reference.alt, "Chart")
        XCTAssertEqual(String(after.characters), " 後半")
        XCTAssertEqual(after.runs.last?.link?.absoluteString, "https://example.com")

        let copyPart = try XCTUnwrap(ChatMarkdownBlock.paragraph(markdown).selectionParts(row: 0, block: 0).first)
        XCTAssertEqual(copyPart.text, "前半 👩🏽‍💻 Chart 後半")
        let afterStart = TranscriptTextPosition(row: 0, offset: try XCTUnwrap(parts.last?.offset))
        let end = TranscriptTextPosition(row: 0, offset: copyPart.text.utf16.count)
        let lastWord = TranscriptDragRange(anchor: afterStart, extent: end)
        XCTAssertEqual(lastWord.text { _ in [copyPart] }, " 後半")
        XCTAssertEqual(lastWord.within(afterStart, length: String(after.characters).utf16.count),
                       NSRange(location: 0, length: 3))
    }

    func testEmptyAltAndRepeatedDestinationsStillProduceDistinctImages() {
        let markdown = "![](plots/chart.png)![](plots/chart.png)![left](plots/chart.png)![right](plots/chart.png)"
        let images = ChatMarkdownBlock.imageReferences(in: markdown)
        XCTAssertEqual(images.map(\.label), ["chart.png", "chart.png", "left", "right"])
        XCTAssertEqual(images.map(\.alt), ["", "", "left", "right"])
    }

    func testLinkedThumbnailKeepsItsOwnDestinationAndEnclosingLink() {
        let markdown = "画像 [![Plot](plot.png)](https://example.com/full-size) and [![Icon](icon.png)](/tmp/icon.png)"
        let images = ChatMarkdownBlock.imageReferences(in: markdown)
        XCTAssertEqual(images.map(\.source), [.workspace(path: "plot.png"), .workspace(path: "icon.png")])
        XCTAssertEqual(images.map { $0.link?.relativeString }, ["https://example.com/full-size", "/tmp/icon.png"])
        XCTAssertEqual(images.map(\.label), ["Plot", "Icon"])
        XCTAssertEqual(ChatMarkdownBlock.imageReferences(in: markdown, includingLocalLinks: true).map(\.source),
                       [.workspace(path: "plot.png"), .workspace(path: "icon.png"), .workspace(path: "/tmp/icon.png")])
    }

    func testImagesInCodeAndEscapedSyntaxStayText() {
        let markdown = #"""
        \![escaped](escaped.png) and `![inline](inline.png)`

            ![indented](indented.png)

        ```markdown
        ![fenced](fenced.png)
        ```

        > ![quoted](quoted.png)

        - ![listed](listed.png)
        """#
        XCTAssertEqual(ChatMarkdownBlock.imageReferences(in: markdown).map(\.label), ["quoted", "listed"])
    }

    func testRemoteImagesRequireHTTPAndNoEmbeddedCredentials() {
        let markdown = """
        ![web](https://example.com/path?id=2)
        ![credentials](https://user:pass@example.com/path)
        ![data](data:image/png;base64,cafe)
        ![remote file](file://example.com/path.png)
        ![ambiguous](//example.com/path.png)
        """
        let images = ChatMarkdownBlock.imageReferences(in: markdown)
        XCTAssertEqual(images.map(\.source),
                       [.web(URL(string: "https://example.com/path?id=2")!), nil, nil, nil, nil])
    }

    func testWorkspaceImagesLoadThroughRelativeAbsoluteAndFileURLPaths() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let imageURL = directory.appendingPathComponent("a plot.png")
        try writeImage(to: imageURL)

        let destinations = ["./a%20plot.png", "<\(imageURL.path)>", imageURL.absoluteString]
        for destination in destinations {
            let image = try XCTUnwrap(ChatMarkdownBlock.imageReferences(in: "![](\(destination))").first)
            let bitmap = await image.load(in: directory.path)
            XCTAssertEqual(bitmap?.width, 1, destination)
            XCTAssertEqual(bitmap?.height, 1, destination)
        }
    }

    func testWorkspaceImagesFallBackForMissingInvalidAndEscapingPaths() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let directory = parent.appendingPathComponent("checkout")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outside = parent.appendingPathComponent("outside.png")
        try writeImage(to: outside)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link.png"), withDestinationURL: outside)
        try Data("not an image".utf8).write(to: directory.appendingPathComponent("invalid.png"))

        for destination in ["missing.png", "invalid.png", "link.png", "../outside.png", outside.absoluteString] {
            let image = try XCTUnwrap(ChatMarkdownBlock.imageReferences(in: "![A plot](\(destination))").first)
            let bitmap = await image.load(in: directory.path)
            XCTAssertNil(bitmap, destination)
            XCTAssertEqual(image.label, "A plot")
        }
    }

    private func writeImage(to url: URL) throws {
        let data = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j3ioAAAAASUVORK5CYII="))
        try data.write(to: url)
    }
}

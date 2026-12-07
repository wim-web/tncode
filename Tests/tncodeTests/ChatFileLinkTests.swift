import XCTest
@testable import tncode

final class ChatFileLinkTests: XCTestCase {
    private func link(in markdown: String) throws -> URL {
        try XCTUnwrap(ChatMarkdownBlock.inline(markdown).runs.compactMap(\.link).first)
    }

    func testAbsolutePathLinkOpensAsFileURL() throws {
        let parsed = try link(in: "[tncode Dev.app](</Users/me/repo/dist/tncode Dev.app>)")
        XCTAssertNil(parsed.scheme)

        let resolved = ChatFileLink.resolved(parsed, fileExists: { _ in true })
        XCTAssertTrue(resolved.isFileURL)
        XCTAssertEqual(resolved.path, "/Users/me/repo/dist/tncode Dev.app")
    }

    func testDropsLineSuffixOnlyWhenTheFileWithoutItExists() throws {
        let file = "/Users/me/repo/Sources/Foo.swift"
        let exists: (String) -> Bool = { $0 == file }
        XCTAssertEqual(ChatFileLink.resolved(try link(in: "[Foo](\(file):42)"), fileExists: exists).path, file)
        XCTAssertEqual(ChatFileLink.resolved(try link(in: "[Foo](\(file):42:7)"), fileExists: exists).path, file)
        XCTAssertEqual(ChatFileLink.resolved(try link(in: "[Foo](\(file)#L42)"), fileExists: exists).path, file)

        let named = "/Users/me/notes:2026"
        XCTAssertEqual(ChatFileLink.resolved(try link(in: "[n](\(named))"), fileExists: { $0 == named }).path, named)
        XCTAssertEqual(ChatFileLink.resolved(try link(in: "[gone](/Users/me/gone.swift:3)"), fileExists: { _ in false }).path,
                       "/Users/me/gone.swift:3")
    }

    @MainActor
    func testFileLinksOpenThroughWorkspaceAndOtherLinksThroughTheChat() throws {
        var files: [String] = []
        var links: [URL] = []
        for markdown in ["[a](</Users/me/repo/dist/tncode Dev.app>)", "[b](<file:///Users/me/repo/dist/tncode Dev.app>)",
                         "[c](https://example.org/a)", "[d](tncode://thread/v1/x)", "[e](Sources/Foo.swift)"] {
            ChatFileLink.open(try link(in: markdown), openFile: { files.append($0.path); return true }) { links.append($0) }
        }
        XCTAssertEqual(files, ["/Users/me/repo/dist/tncode Dev.app", "/Users/me/repo/dist/tncode Dev.app"])
        XCTAssertEqual(links.map(\.absoluteString), ["https://example.org/a", "tncode://thread/v1/x", "Sources/Foo.swift"])
    }

    func testLeavesOtherLinksUnchanged() throws {
        for markdown in ["[site](https://example.org/a)", "[file](file:///Users/me/a.txt)", "[rel](Sources/Foo.swift)",
                         "[anchor](#top)", "[host](//example.org/a)", "[mail](mailto:me@example.org)"] {
            let parsed = try link(in: markdown)
            XCTAssertEqual(ChatFileLink.resolved(parsed, fileExists: { _ in true }), parsed, markdown)
        }
    }
}

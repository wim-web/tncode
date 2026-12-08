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

    // MARK: Files in the thread's workspace

    private let workspace = "/Users/me/repo"
    private func disk(_ files: Set<String>, folders: Set<String> = []) -> ChatFileLink.Disk {
        .init(exists: { files.contains($0) || folders.contains($0) }, isFile: { files.contains($0) }, home: "/Users/me")
    }

    func testLinkTargetsReadRelativePathsAndPositions() throws {
        let file = "/Users/me/repo/Sources/Foo.swift"
        let disk = disk([file, "/Users/me/repo/Foo.swift", "/Users/me/notes.md"])
        func target(_ markdown: String) throws -> ChatFileLink.Target? {
            ChatFileLink.target(try link(in: markdown), directory: workspace, disk: disk)
        }
        XCTAssertEqual(try target("[a](Sources/Foo.swift)"), .init(path: file))
        XCTAssertEqual(try target("[a](Sources/Foo.swift:42)"), .init(path: file, line: 42))
        XCTAssertEqual(try target("[a](Sources/Foo.swift:42:7)"), .init(path: file, line: 42))
        XCTAssertEqual(try target("[a](Sources/Foo.swift:42-64)"), .init(path: file, line: 42))
        XCTAssertEqual(try target("[a](Sources/Foo.swift#L42)"), .init(path: file, line: 42))
        XCTAssertEqual(try target("[a](Sources/Foo.swift#L42C3)"), .init(path: file, line: 42))
        XCTAssertEqual(try target("[a](./Sources/../Sources/Foo.swift#L42-L64)"), .init(path: file, line: 42))
        XCTAssertEqual(try target("[a](\(file):9)"), .init(path: file, line: 9))
        XCTAssertEqual(try target("[a](file://\(file)#L3)"), .init(path: file, line: 3))
        XCTAssertEqual(try target("[a](Foo.swift:12)"), .init(path: "/Users/me/repo/Foo.swift", line: 12))
        XCTAssertEqual(try target("[a](~/notes.md)"), .init(path: "/Users/me/notes.md"))
        // A relative path names a file only when the file is there; other links are not files.
        XCTAssertNil(try target("[a](Sources/Gone.swift)"))
        XCTAssertNil(try target("[a](https://example.org/Sources/Foo.swift)"))
        XCTAssertNil(try target("[a](mailto:me@example.org)"))
        XCTAssertNil(ChatFileLink.target(try link(in: "[a](Sources/Foo.swift)"), directory: nil, disk: disk))
    }

    func testInlineCodeReadsAsAFilePathOnlyWhenItIsShapedLikeOne() {
        func path(_ code: String) -> String? { ChatFileLink.inlineCodeCandidate(code)?.path }
        XCTAssertEqual(path("Sources/tncode/Foo.swift"), "Sources/tncode/Foo.swift")
        XCTAssertEqual(path("Foo.swift:42"), "Foo.swift")
        XCTAssertEqual(ChatFileLink.inlineCodeCandidate("Sources/Foo.swift:42:7")?.line, 42)
        XCTAssertEqual(ChatFileLink.inlineCodeCandidate("Sources/Foo.swift#L12-L20")?.line, 12)
        XCTAssertEqual(path("./scripts/build-app.sh"), "./scripts/build-app.sh")
        XCTAssertEqual(path("~/.tncode/workspace.json"), "~/.tncode/workspace.json")
        XCTAssertEqual(path("/Users/me/repo/Makefile"), "/Users/me/repo/Makefile")
        XCTAssertEqual(path("docs/Makefile"), "docs/Makefile")
        for code in ["Foo.swift", "origin/main", "application/json", "and/or", "swift build", "https://example.org/a.html",
                     "src/.../Foo.swift", "pkg/v1.2", "Sources/tncode/", "<owner>/<repo>.git", "a`b/c.swift", ""] {
            XCTAssertNil(path(code), code)
        }
    }

    func testPathsWrittenWithoutALinkGetOneWhenTheFileExists() throws {
        let file = "/Users/me/repo/Sources/Foo.swift"
        let other = "/Users/me/other/Bar.swift"
        let disk = disk([file, other], folders: ["/Users/me/repo/Sources"])
        let text = NSMutableAttributedString(ChatMarkdownBlock.inline(
            "See `Sources/Foo.swift:42`, `Sources/Gone.swift`, `Sources`, `origin/main`, \(other):7. and [Foo](Sources/Foo.swift)."))
        ChatFileLink.addMissingLinks(to: text, directory: workspace, disk: disk)
        var links: [String: URL] = [:]
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if let url = value as? URL { links[(text.string as NSString).substring(with: range)] = url }
        }
        XCTAssertEqual(Set(links.keys), ["Sources/Foo.swift:42", "\(other):7", "Foo"])
        XCTAssertEqual(ChatFileLink.target(try XCTUnwrap(links["Sources/Foo.swift:42"]), disk: disk), .init(path: file, line: 42))
        XCTAssertEqual(ChatFileLink.target(try XCTUnwrap(links["\(other):7"]), disk: disk), .init(path: other, line: 7))
        // The Markdown link keeps the destination it was written with.
        XCTAssertEqual(links["Foo"]?.absoluteString, "Sources/Foo.swift")
        // The text itself is untouched, so selection offsets hold.
        XCTAssertEqual(text.string, "See Sources/Foo.swift:42, Sources/Gone.swift, Sources, origin/main, \(other):7. and Foo.")

        let relative = NSMutableAttributedString(ChatMarkdownBlock.inline("`Sources/Foo.swift`"))
        ChatFileLink.addMissingLinks(to: relative, directory: nil, disk: disk)
        XCTAssertNil(relative.attribute(.link, at: 0, effectiveRange: nil))
    }

    @MainActor
    func testWorkspaceFilesOpenInThePanelAndTheRestInTheirApp() throws {
        let file = "/Users/me/repo/Sources/Foo.swift"
        let disk = disk([file])
        var shown: [ChatFileLink.Target] = []
        var opened: [String] = []
        let url = try link(in: "[a](Sources/Foo.swift:42)")
        ChatFileLink.open(url, directory: workspace, disk: disk, openInWorkspace: { shown.append($0); return true },
                          openFile: { opened.append($0.path); return true }) { _ in XCTFail("Not a web link") }
        XCTAssertEqual(shown, [.init(path: file, line: 42)])
        XCTAssertEqual(opened, [])
        // The panel turned it down, as for a ⌘-click or a file outside the workspace: the default app opens it.
        ChatFileLink.open(url, directory: workspace, disk: disk, openInWorkspace: { _ in false },
                          openFile: { opened.append($0.path); return true }) { _ in XCTFail("Not a web link") }
        XCTAssertEqual(opened, [file])

        XCTAssertEqual(ChatFileLink.workspacePath(of: file, in: workspace), "Sources/Foo.swift")
        XCTAssertEqual(ChatFileLink.workspacePath(of: "/Users/me/repo/a/../Sources/Foo.swift", in: workspace + "/"), "Sources/Foo.swift")
        XCTAssertNil(ChatFileLink.workspacePath(of: "/Users/me/repository/Foo.swift", in: workspace))
        XCTAssertNil(ChatFileLink.workspacePath(of: workspace, in: workspace))
    }
}

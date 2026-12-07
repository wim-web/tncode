import XCTest
@testable import tncode

final class ChatVisualizationTests: XCTestCase {
    private let marker = #"visualize{"path":"work/visualizations/claude-account-flow.html","title":"Claude アカウントの追加と選択","mode":"wide"}"#

    func testSavedAssistantReplyKeepsThePreviewBetweenItsParagraphs() throws {
        let reply = "登録画面です。\r\n\r\n" + marker + "\r\n\r\nモデル選択"
        let reference = try XCTUnwrap(ChatVisualization(line: marker[...]))
        XCTAssertEqual(ChatMarkdownBlock.parse(TranscriptText.displaySource(reply, role: .assistant, format: .markdownBlocks)), [
            .paragraph("登録画面です。"), .visualization(reference), .paragraph("モデル選択")
        ])
        XCTAssertEqual(ChatMarkdownBlock.parse(marker + "  "), [.visualization(reference)])
        XCTAssertEqual(ChatMarkdownBlock.visualization(reference).selectionParts(row: 0, block: 1).first?.text,
                       "Claude アカウントの追加と選択")
        XCTAssertEqual(TranscriptText.displaySource(reply, role: .assistant),
                       "登録画面です。\r\n\r\nClaude アカウントの追加と選択\r\n\r\nモデル選択")
        XCTAssertEqual(String(TranscriptText.rendered(marker, role: .assistant).characters), reference.label)
        XCTAssertEqual(String(TranscriptText.rendered(marker, role: .user).characters), marker)
    }

    func testExamplesAndIncompleteStreamingReferencesRemainText() {
        for text in ["```\n" + marker + "\n```", "> " + marker, "    " + marker, "- " + marker,
                     "`example\n" + marker + "\nend`", "example " + marker, String(marker.dropLast())] {
            XCTAssertFalse(ChatMarkdownBlock.parse(text).contains { if case .visualization = $0 { true } else { false } })
            XCTAssertEqual(TranscriptText.displaySource(text, role: .assistant), text)
        }
    }

    func testHTMLIsReadOnlyFromTheDisplayingThreadsCheckout() throws {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fileManager.removeItem(at: root) }
        let folder = root.appendingPathComponent("work/visualizations")
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("claude-account-flow.html")
        let html = "<form><label>表示名<input></label><button>追加</button></form>"
        try html.write(to: file, atomically: true, encoding: .utf8)

        func reference(_ path: String) throws -> ChatVisualization {
            let json = try JSONEncoder().encode(["path": path])
            let directive = "visualize" + String(decoding: json, as: UTF8.self) + ""
            return try XCTUnwrap(ChatVisualization(line: directive[...]))
        }
        XCTAssertEqual(try reference(file.path).html(in: root.path), html)
        XCTAssertEqual(try reference("work/visualizations/claude-account-flow.html").html(in: root.path), html)
        XCTAssertEqual(try reference(file.path).label, file.lastPathComponent)
        XCTAssertThrowsError(try reference(file.path).html(in: root.appendingPathComponent("another-thread").path))
        XCTAssertThrowsError(try reference(file.path).html(in: nil))
        try fileManager.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: folder)
        for path in ["alias/claude-account-flow.html", "../other.html", "missing.html", "notes.txt"] {
            XCTAssertThrowsError(try reference(path).html(in: root.path))
        }
        try Data(repeating: 65, count: WorkspaceFiles.textLimit + 1).write(to: file)
        XCTAssertThrowsError(try reference(file.path).html(in: root.path))
    }
}

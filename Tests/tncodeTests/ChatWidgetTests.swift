import SwiftUI
import XCTest
@testable import tncode

final class ChatWidgetTests: XCTestCase {
    private let id = UUID(uuidString: "0F8FAD5B-D9CB-469F-A165-70867728950E")!

    func testAWidgetRowFromTheSidecarIsNotTheTurnsReply() throws {
        // agent-transcript.mjs's agentHistory and worker.mjs's history() send a widget this way.
        let json = #"{"id":"w1","role":"assistant","text":"launch_states","widget":{"id":"0F8FAD5B-D9CB-469F-A165-70867728950E","title":"launch_states"},"canFork":false}"#
        let message = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        XCTAssertEqual(message.widget, ChatWidget(id: id, title: "launch_states"))
        XCTAssertFalse(message.isReply)
        XCTAssertTrue(ChatMessage(id: "a1", role: .assistant, text: "Done").isReply)
        XCTAssertFalse(ChatMessage(id: "p1", role: .assistant, text: "Working", isProgress: true).isReply)
        XCTAssertFalse(ChatMessage(id: "u1", role: .user, text: "Ask").isReply)

        // The transcript snapshot keeps the widget.
        let saved = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(saved, message)
    }

    func testMergeBackLeavesWidgetsInTheFork() throws {
        let messages = [
            ChatMessage(id: "parent-1", role: .user, text: "Question"),
            ChatMessage(id: "parent-2", role: .assistant, text: "Reply"),
            ChatMessage(id: "u1", role: .user, text: "Mock it"),
            ChatMessage(id: "w1", role: .assistant, text: "launch_states", widget: ChatWidget(id: id, title: "launch_states")),
            ChatMessage(id: "a1", role: .assistant, text: "Here it is"),
        ]
        let source = try XCTUnwrap(MergeBack.source(in: messages, after: "parent-2", running: false))
        XCTAssertEqual(source.items.map(\.id), ["u1", "a1"])
        XCTAssertNil(MergeBack.source(in: Array(messages.prefix(4)), after: "parent-2", running: false),
                     "A turn that only showed a widget has no reply yet.")
    }

    func testHTMLIsReadFromTheThreadsHistoryFolder() throws {
        let fileManager = FileManager.default
        let history = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fileManager.removeItem(at: history) }
        let folder = history.appendingPathComponent(ChatWidget.folder, isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let widget = ChatWidget(id: id, title: "launch_states")
        XCTAssertThrowsError(try widget.html(in: history), "A widget whose HTML is gone shows nothing.")

        let html = "<div class=\"card\">起動中</div>"
        try html.write(to: folder.appendingPathComponent("\(id.uuidString).html"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try widget.html(in: history), html)

        let linked = ChatWidget(id: UUID(), title: "linked")
        try fileManager.createSymbolicLink(at: folder.appendingPathComponent("\(linked.id.uuidString).html"),
                                           withDestinationURL: folder.appendingPathComponent("\(id.uuidString).html"))
        XCTAssertThrowsError(try linked.html(in: history), "The folder's own files only.")

        let large = ChatWidget(id: UUID(), title: "large")
        try Data(count: ChatWidget.maxBytes + 1).write(to: folder.appendingPathComponent("\(large.id.uuidString).html"))
        XCTAssertThrowsError(try large.html(in: history))
    }

    func testWidgetWithEmbeddedImagesCanExceedTheSourceLimitButCannotReadThroughALinkedFolder() throws {
        let files = FileManager.default
        let history = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: history) }
        let folder = history.appendingPathComponent(ChatWidget.folder)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let widget = ChatWidget(id: id, title: "compare")
        let html = "<img src=\"data:image/png;base64," + String(repeating: "A", count: 2_000_000) + "\">"
        let page = folder.appendingPathComponent("\(id.uuidString).html")
        try html.write(to: page, atomically: true, encoding: .utf8)
        XCTAssertEqual(try widget.html(in: history).utf8.count, html.utf8.count)

        try "<p>outside</p>".write(to: page, atomically: true, encoding: .utf8)
        let other = history.appendingPathComponent("other")
        try files.moveItem(at: folder, to: other)
        try files.createSymbolicLink(at: folder, withDestinationURL: other)
        XCTAssertThrowsError(try widget.html(in: history))
    }

    func testThemeGivesTheWidgetEveryVariableReadMeNames() {
        for scheme in [ColorScheme.light, .dark] {
            let theme = ChatWidgetTheme(palette: T3Palette(scheme), typography: T3Typography())
            XCTAssertEqual(theme.colorScheme, scheme == .dark ? "dark" : "light")
            // visualize-tools.mjs's coreRules lists these.
            for name in ["text", "text-secondary", "background", "surface", "surface-muted", "border", "accent",
                         "on-accent", "link", "success", "warning", "danger", "info", "code-background"] {
                XCTAssertTrue(theme.variables.contains("--color-\(name): rgb("), name)
            }
            XCTAssertTrue(theme.variables.contains("--font-sans: -apple-system"))
            XCTAssertTrue(theme.variables.contains("--font-mono: ui-monospace"))
            XCTAssertTrue(theme.variables.contains("--radius: "))
            XCTAssertTrue(theme.frameStyle.contains("background: transparent"))
        }
        XCTAssertNotEqual(ChatWidgetTheme(palette: T3Palette(.light), typography: T3Typography()),
                          ChatWidgetTheme(palette: T3Palette(.dark), typography: T3Typography()))
    }

    func testColorsAndFontsAreSafeCSS() {
        XCTAssertEqual(ChatWidgetTheme.css(Color(red: 1, green: 0, blue: 0), dark: false), "rgb(255 0 0)")
        XCTAssertEqual(ChatWidgetTheme.css(Color(red: 0, green: 0, blue: 1).opacity(0.5), dark: true),
                       "rgb(0 0 255 / 0.500)")
        XCTAssertEqual(ChatWidgetTheme.family("", fallback: "sans-serif"), "sans-serif")
        XCTAssertEqual(ChatWidgetTheme.family(" Hiragino Sans ", fallback: "sans-serif"), "\"Hiragino Sans\", sans-serif")
        XCTAssertEqual(ChatWidgetTheme.family("A\"; } </style><script>", fallback: "serif"), "\"A  /stylescript\", serif")
    }
}

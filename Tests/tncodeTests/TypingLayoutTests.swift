import AppKit
import SwiftUI
import XCTest
@testable import tncode

/// What keeps the main thread free for typing, checked in the window's own content, drawn offscreen as
/// WorkspacePerformanceTests draws it. Run it with TNCODE_DESIGN_SNAPSHOTS set to a folder.
@MainActor
final class TypingLayoutTests: XCTestCase {
    /// SwiftUI's `.textSelection(.enabled)` lays an AppKit text field over the text. In a row of the transcript's
    /// lazy stack that field invalidates its size on every update, the stack lays its rows out and updates them in
    /// reply, and the main thread never comes free. A reply with a code block, a notice and a secret card are the
    /// rows that had such text.
    func testTranscriptRowsHostNoSwiftUITextSelection() throws {
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open())
        defer { workspace.close() }
        let prompt = try workspace.send("Summarize it")
        workspace.connection.emit(.notice(PiNotice(level: .warning, code: .skillUnreadable, text: "/skills/review/SKILL.md")))
        workspace.connection.emit(.partial("Run it like this:\n\n```swift\nlet value = 1\n```\n\nThen read the log."))
        let scope = AgentQuestionScope(threadID: workspace.thread.id, turnID: prompt.turnID, requestID: UUID())
        workspace.connection.emit(.agentQuestion(.init(
            scope: scope, questions: [],
            secret: SecretRequest(label: "API token", reason: "The deploy needs it.", url: URL(string: "https://example.com/tokens")))))
        workspace.settle()
        XCTAssertNotNil(workspace.model.pendingAgentQuestion?.request.secret, "The secret card did not open.")

        let transcript = try XCTUnwrap(workspace.transcript, "The transcript is missing.")
        var hosted: [String] = []
        func visit(_ view: NSView) {
            hosted.append(String(describing: type(of: view)))
            view.subviews.forEach(visit)
        }
        visit(transcript)
        // The rows are there, drawn by the app's own text views.
        XCTAssertGreaterThanOrEqual(hosted.filter { $0.contains("SelectableTranscriptText") }.count, 6)
        XCTAssertEqual(hosted.filter { $0.contains("SelectionOverlay") || $0.contains("SelectionTextField") }, [])
    }

    /// The field tells SwiftUI of a new size only when its text needs another height, since SwiftUI answers by
    /// laying the whole window out. The composer still grows with its lines and shrinks when they go.
    func testTheComposerGrowsAndShrinksWithItsLines() throws {
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open())
        defer { workspace.close() }
        let field = try XCTUnwrap(workspace.composerField, "The composer field is missing.")
        XCTAssertTrue(workspace.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        func type(_ text: String) {
            editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            workspace.settle()
        }
        let empty = field.frame.height
        type("Rename the helper")
        XCTAssertEqual(field.frame.height, empty, "One line fits the empty composer's height.")
        for _ in 0..<5 {
            editor.insertNewlineIgnoringFieldEditor(nil)
            type("and its callers")
        }
        let grown = field.frame.height
        XCTAssertGreaterThan(grown, empty, "Six lines need a taller composer.")
        for _ in 0..<6 {
            editor.insertNewlineIgnoringFieldEditor(nil)
            type("and their tests")
        }
        let limit = field.frame.height
        XCTAssertGreaterThan(limit, grown, "Twelve lines need more room than six.")
        for _ in 0..<3 {
            editor.insertNewlineIgnoringFieldEditor(nil)
            type("and the notes")
        }
        XCTAssertEqual(field.frame.height, limit, "The composer stops growing at its line limit.")
        editor.selectAll(nil)
        type("")
        XCTAssertEqual(workspace.model.draft, "")
        XCTAssertEqual(field.frame.height, empty, "The emptied composer did not shrink back.")
    }
}

/// The workspace view over a model with one thread that has a short history, in a window that is never shown.
@MainActor private final class OffscreenWorkspace {
    let model: WorkspaceModel
    let host: NSView
    let window: NSWindow
    let thread: Conversation
    private let root: URL
    private let defaults: UserDefaults
    private let suite: String
    private var connections: [Connection] = []

    var connection: Connection { connections[connections.count - 1] }

    init(session: DesignSnapshotSession) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "typing-layout-\(UUID().uuidString)")
        let folder = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        thread = Conversation(id: UUID(), title: "Sent thread", lastActiveAt: Date().addingTimeInterval(-600), isDraft: false)
        let project = Project(id: UUID(), path: folder.path, title: "project", conversations: [thread],
                              selectedConversation: thread.id, createdAt: Date().addingTimeInterval(-86400))
        try WorkspaceStore(root: root).save(Workspace(projects: [project], selectedProject: project.id,
                                                      model: ModelSettings(model: "claude-opus-4-5", thinkingLevel: .low),
                                                      welcomeCompleted: true))
        var opened: [Connection] = []
        var record: (Connection) -> Void = { opened.append($0) }
        model = WorkspaceModel(root: root, keychainService: "typing-layout-\(UUID().uuidString)",
                               credentialExists: { _ in true }, readCredential: { _ in "fixture" },
                               makeProcess: { _, _ in
            let connection = Connection()
            record(connection)
            return connection
        }, makeGhq: { nil })
        model.start()
        suite = "TypingLayout.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let pasteboard = NSPasteboard(name: .init("dev.tncode.typing-layout.\(UUID().uuidString)"))
        let hosting = NSHostingView(rootView: WorkspaceView(model: model, chatWidthMode: .comfortable,
                                                            browserDefaults: defaults, workspacePasteboard: pasteboard)
            .defaultAppStorage(defaults)
            .frame(minWidth: 800, minHeight: 540))
        hosting.sizingOptions = []
        host = hosting
        window = session.makeOffscreenWindow(size: NSSize(width: 1080, height: 720), styleMask: [.titled, .resizable])
        window.contentView = hosting
        connections = opened
        record = { [weak self] in self?.connections.append($0) }
        model.selectConversation(thread.id, in: project.id)
        settle()
        if model.phase != .ready { throw XCTSkip("The thread did not open.") }
    }

    func close() {
        window.close()
        model.terminate()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    /// Sends `text` from the composer and has the worker record it, which leaves the turn running.
    func send(_ text: String) throws -> SendPrompt {
        model.draft = text
        model.send()
        let prompt = try XCTUnwrap(connection.prompts.last, "The prompt did not reach the worker.")
        connection.emit(.history([ChatMessage(id: prompt.turnID.uuidString, role: .user, text: prompt.text)]))
        settle()
        XCTAssertEqual(model.phase, .running)
        return prompt
    }

    /// The document of the transcript's scroll view, the widest and tallest one in the window.
    var transcript: NSView? {
        var found: [NSScrollView] = []
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView, scroll.frame.width > host.bounds.width / 2 { found.append(scroll) }
            view.subviews.forEach(visit)
        }
        visit(host)
        return found.max { $0.frame.height < $1.frame.height }?.documentView
    }

    var composerField: NSTextField? {
        func find(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.accessibilityIdentifier() == "composer" { return field }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(host)
    }

    /// Runs the main run loop until the view stops working, as WorkspacePerformanceTests does.
    func settle() {
        var quiet = 0
        var passes = 0
        while quiet < 3 && passes < 400 {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            host.layoutSubtreeIfNeeded()
            CATransaction.flush()
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.004))
            quiet = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started < 150_000 ? quiet + 1 : 0
            passes += 1
        }
    }

    @MainActor final class Connection: PiConnection {
        var onEvent: ((PiEvent) -> Void)?
        var onClose: (() -> Void)?
        private(set) var prompts: [SendPrompt] = []
        private let history = [ChatMessage(id: "u1", role: .user, text: "First question"),
                               ChatMessage(id: "a1", role: .assistant,
                                           text: "First answer:\n\n```sh\nswift test\n```\n\n| a | b |\n| --- | --- |\n| 1 | 2 |")]

        func send(_ command: any Encodable) throws {
            if command is OpenConversation {
                let history = history
                DispatchQueue.main.async { [weak self] in self?.onEvent?(.ready(history, supportsImages: false)) }
            }
            if let prompt = command as? SendPrompt { prompts.append(prompt) }
        }

        func emit(_ event: PiEvent) {
            if case .history(let messages) = event { onEvent?(.history(history + messages)) } else { onEvent?(event) }
        }

        func close() {
            onEvent = nil
            onClose = nil
        }
    }
}

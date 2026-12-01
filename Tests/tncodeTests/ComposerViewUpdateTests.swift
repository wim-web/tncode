import AppKit
import SwiftUI
import XCTest
@testable import tncode

/// A typed character no longer tells the whole workspace view, only what it shows from the draft. This types into
/// the real composer of the window's content, drawn offscreen as WorkspacePerformanceTests draws it, and checks by
/// their pixels that those places still follow: the sidebar row of a thread left with unsent text, Send, and the
/// queue button while a turn runs. Offscreen, SwiftUI builds no accessibility tree to ask instead. Run it with
/// TNCODE_DESIGN_SNAPSHOTS set to a folder.
@MainActor
final class ComposerViewUpdateTests: XCTestCase {
    func testWhatTheViewShowsFromTheDraftFollowsTyping() throws {
        let session = try DesignSnapshotSession.open()
        let root = FileManager.default.temporaryDirectory.appending(path: "composer-view-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let now = Date()
        let sent = Conversation(id: UUID(), title: "Sent thread", lastActiveAt: now.addingTimeInterval(-600), isDraft: false)
        let other = Conversation(id: UUID(), title: "Other thread", lastActiveAt: now.addingTimeInterval(-900), isDraft: false)
        let project = Project(id: UUID(), path: folder.path, title: "project", conversations: [sent, other],
                              selectedConversation: other.id, createdAt: now.addingTimeInterval(-86400))
        try WorkspaceStore(root: root).save(Workspace(projects: [project], selectedProject: project.id,
                                                      model: ModelSettings(model: "claude-opus-4-5", thinkingLevel: .low),
                                                      welcomeCompleted: true))
        var connections: [ViewUpdateConnection] = []
        let model = WorkspaceModel(root: root, keychainService: "composer-view-\(UUID().uuidString)",
                                   credentialExists: { _ in true }, readCredential: { _ in "fixture" },
                                   makeProcess: { _, _ in
            let connection = ViewUpdateConnection()
            connections.append(connection)
            return connection
        }, makeGhq: { nil })
        defer { model.terminate() }
        model.start()

        let suite = "ComposerViewUpdate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pasteboard = NSPasteboard(name: .init("dev.tncode.composer-view.\(UUID().uuidString)"))
        let host = NSHostingView(rootView: WorkspaceView(model: model, chatWidthMode: .comfortable, browserDefaults: defaults,
                                                         workspacePasteboard: pasteboard)
            .defaultAppStorage(defaults)
            .frame(minWidth: 800, minHeight: 540))
        host.sizingOptions = []
        let window = session.makeOffscreenWindow(size: NSSize(width: 1080, height: 720), styleMask: [.titled, .resizable])
        window.contentView = host
        defer { window.close() }
        func open(_ thread: Conversation) {
            window.makeFirstResponder(nil)
            model.selectConversation(thread.id, in: project.id)
            settle(host)
        }
        func type(_ text: String) throws {
            let editor = try focusComposer(in: host, window: window)
            for character in text {
                editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
                settle(host)
            }
        }
        func clear() throws {
            let editor = try focusComposer(in: host, window: window)
            editor.selectAll(nil)
            editor.insertText("", replacementRange: editor.selectedRange())
            settle(host)
        }
        /// The right end of the composer card's bottom row, under the field: Send, Queue or Stop.
        func actions() throws -> Data? {
            let field = try XCTUnwrap(composerField(in: host))
            let frame = field.convert(field.bounds, to: host)
            let top = host.isFlipped ? frame.maxY + 2 : frame.minY - 38
            return pixels(of: host, in: NSRect(x: frame.maxX - 72, y: top, width: 84, height: 36))
        }
        /// The sidebar's rows.
        func sidebar() -> Data? {
            pixels(of: host, in: NSRect(x: 0, y: 0, width: 220, height: host.bounds.height))
        }

        open(other)
        let quietSidebar = sidebar()
        open(sent)
        XCTAssertEqual(model.phase, .ready)

        // The thread left with unsent text shows the pen in its row; cleared, it shows none.
        try type("Left unsent")
        open(other)
        XCTAssertNotEqual(sidebar(), quietSidebar, "The thread left with unsent text shows no pen.")
        open(sent)
        try clear()
        open(other)
        XCTAssertEqual(sidebar(), quietSidebar)
        open(sent)

        // Send turns on with the first character that isn't blank and off when the text goes.
        let empty = try actions()
        try type(" ")
        XCTAssertEqual(try actions(), empty, "Blank text has nothing to send.")
        try type("R")
        let ready = try actions()
        XCTAssertNotEqual(ready, empty, "Send did not turn on.")
        try type("ename the helper")
        XCTAssertEqual(model.draft, " Rename the helper")
        XCTAssertEqual(try actions(), ready)
        try clear()
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(try actions(), empty, "Send did not turn off.")

        // While a turn runs, a typed message swaps Stop for the queue button, and Stop returns when the text goes.
        try type("Summarize it")
        window.makeFirstResponder(nil)
        model.send()
        let connection = try XCTUnwrap(connections.last)
        let prompt = try XCTUnwrap(connection.prompts.last)
        connection.emit(.history([ChatMessage(id: prompt.turnID.uuidString, role: .user, text: prompt.text)]))
        settle(host)
        XCTAssertEqual(model.phase, .running)
        XCTAssertEqual(model.draft, "")
        let stop = try actions()
        try type("T")
        let queue = try actions()
        XCTAssertNotEqual(queue, stop, "The queue button did not replace Stop.")
        try type("hen the tests")
        XCTAssertEqual(try actions(), queue)
        try clear()
        XCTAssertEqual(try actions(), stop, "Stop did not come back.")

    }

    private func composerField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable, field.accessibilityIdentifier() == "composer" { return field }
        return view.subviews.lazy.compactMap(composerField).first
    }

    private func focusComposer(in host: NSView, window: NSWindow) throws -> NSTextView {
        let field = try XCTUnwrap(composerField(in: host), "The composer field is missing.")
        if let editor = field.currentEditor() as? NSTextView { return editor }
        XCTAssertTrue(window.makeFirstResponder(field))
        return try XCTUnwrap(field.currentEditor() as? NSTextView)
    }

    private func pixels(of view: NSView, in rect: NSRect) -> Data? {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        view.cacheDisplay(in: rect, to: bitmap)
        return bitmap.bitmapData.map { Data(bytes: $0, count: bitmap.bytesPerRow * bitmap.pixelsHigh) }
    }

    /// Runs the main run loop until the view stops working, as WorkspacePerformanceTests does.
    private func settle(_ host: NSView) {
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
}

@MainActor private final class ViewUpdateConnection: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private(set) var prompts: [SendPrompt] = []
    private let history = [ChatMessage(id: "u1", role: .user, text: "First question"),
                           ChatMessage(id: "a1", role: .assistant, text: "First answer")]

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

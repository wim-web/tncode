import AppKit
import Carbon
import SwiftUI
import XCTest
@testable import tncode

/// What keeps the main thread free for typing, checked in the window's own content, drawn offscreen as
/// WorkspacePerformanceTests draws it. Run it with TNCODE_DESIGN_SNAPSHOTS set to a folder.
@MainActor
final class TypingLayoutTests: XCTestCase {
    private func history(_ count: Int, named name: String) -> [ChatMessage] {
        let paragraph = String(repeating: "This sentence wraps onto another line. ", count: 6)
        return (0..<count).map { index in
            let label = "\(name) message \(index)"
            let tall = index % 4 == 1
            let body = tall ? (0..<12).map { "Section \($0). \(paragraph)" }.joined(separator: "\n\n") + "\n\n" : ""
            return ChatMessage(id: label, role: index.isMultiple(of: 2) ? .user : .assistant, text: body + label)
        }
    }

    func testOpeningThreadsShowsTheirLastReplyAboveTheComposer() throws {
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open())
        defer { workspace.close() }

        for count in [6, 120] {
            let messages = history(count, named: "First")
            workspace.connection.emit(.history(messages))
            XCTAssertTrue(workspace.settle(), "The transcript kept laying itself out after its history arrived.")
            try workspace.assertVisible("First message \(count - 1)")
        }

        let document = try XCTUnwrap(workspace.transcript)
        let rows = Set(workspace.textRuns(in: document).compactMap { $0.owner == nil ? nil : $0.start.row })
        XCTAssertLessThan(rows.count, 60, "A long transcript should mount only the rows near the viewport.")

        var second = history(120, named: "Second")
        let project = try XCTUnwrap(workspace.model.project)
        let directory = WorkspaceStore.historyComponents(project: project.id, conversation: workspace.secondThread.id)
            .reduce(workspace.model.root) { $0.appending(path: $1) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        TranscriptSnapshot.save(second, threadID: workspace.secondThread.id, in: directory)
        try workspace.scrollToStart()
        workspace.model.selectConversation(workspace.secondThread.id, in: project.id)
        workspace.settle()
        XCTAssertEqual(workspace.model.phase, .connecting)
        try workspace.assertVisible("Second message 119")

        // The live worker may have more text for the last message than the snapshot on disk.
        let updatedReply = String(repeating: "A later paragraph from the worker.\n\n", count: 50) + "The final line from the worker"
        second[119] = ChatMessage(id: second[119].id, role: .assistant, text: updatedReply)
        workspace.connection.emit(.ready(second, supportsImages: false))
        XCTAssertTrue(workspace.settle(), "The transcript kept laying itself out after the live reply arrived.")
        try workspace.assertVisible("The final line from the worker")
        let lines = try second.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try lines.joined(separator: "\n").write(to: directory.appending(path: WorkspaceHistory.agentMessagesFile),
                                               atomically: true, encoding: .utf8)
        for index in [0, 70] {
            let text = second[index].text
            let scope = try XCTUnwrap(workspace.model.threadFindScope)
            let occurrence = TranscriptOccurrence(messageID: second[index].id, range: NSRange(location: 0, length: text.utf16.count))
            workspace.model.threadFind = ThreadFindSession(thread: scope, term: .literal(text), occurrence: occurrence)
            workspace.settle()
            try workspace.assertVisible(text, highlighted: true)
        }
        // Closing Find leaves the reader where they were instead of snapping back to the bottom.
        workspace.model.threadFind = nil
        workspace.settle()
        try workspace.assertVisible(second[70].text)
    }

    func testSwitchingBetweenLongShortAndDraftThreadsAlwaysShowsTheChat() throws {
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open())
        defer { workspace.close() }
        let project = try XCTUnwrap(workspace.model.project)

        let longDir = WorkspaceStore.historyComponents(project: project.id, conversation: workspace.thread.id)
            .reduce(workspace.model.root) { $0.appending(path: $1) }
        try FileManager.default.createDirectory(at: longDir, withIntermediateDirectories: true)
        let longHistory = history(120, named: "Long")
        workspace.connection.emit(.history(longHistory))
        workspace.settle()
        try workspace.assertVisible("Long message 119")
        let longClip = try XCTUnwrap(workspace.transcript?.enclosingScrollView?.contentView)
        XCTAssertGreaterThan(longClip.bounds.origin.y, 2000, "The long thread should be scrolled far down.")

        // Long thread -> short thread (2 messages, shorter than the viewport): must reset to top and show them,
        // never leaving the clip stranded past the short document height.
        let shortHistory = [
            ChatMessage(id: "short-0", role: .user, text: "Short thread question"),
            ChatMessage(id: "short-1", role: .assistant, text: "Short thread answer")
        ]
        let secondDir = WorkspaceStore.historyComponents(project: project.id, conversation: workspace.secondThread.id)
            .reduce(workspace.model.root) { $0.appending(path: $1) }
        try FileManager.default.createDirectory(at: secondDir, withIntermediateDirectories: true)
        TranscriptSnapshot.save(shortHistory, threadID: workspace.secondThread.id, in: secondDir)
        workspace.model.selectConversation(workspace.secondThread.id, in: project.id)
        workspace.settle()
        try workspace.assertVisible("Short thread question")
        try workspace.assertVisible("Short thread answer")
        workspace.connection.emit(.ready(shortHistory, supportsImages: false))
        workspace.settle()
        try workspace.assertVisible("Short thread answer")

        // Short thread -> Draft -> back to Long thread: must re-mount at the last reply above the composer.
        workspace.model.addConversation(in: project.id)
        workspace.settle()
        workspace.model.selectConversation(workspace.thread.id, in: project.id)
        workspace.settle()
        try workspace.assertVisible("Long message 119")
        workspace.connection.emit(.ready(longHistory, supportsImages: false))
        workspace.settle()
        try workspace.assertVisible("Long message 119")

        // Empty connecting thread (no snapshot on disk) -> worker delivers 120 messages: must land on the last reply.
        try? FileManager.default.removeItem(at: secondDir.appending(path: TranscriptSnapshot.fileName))
        workspace.model.selectConversation(workspace.secondThread.id, in: project.id)
        workspace.settle()
        XCTAssertTrue(workspace.model.messages.isEmpty)
        let delayed = history(120, named: "Delayed")
        workspace.connection.emit(.ready(delayed, supportsImages: false))
        workspace.settle()
        try workspace.assertVisible("Delayed message 119")
    }

    func testResizingTheWindowKeepsBothTailAndScrolledHistoryInPlace() throws {
        // `.full` width mode changes the transcript lane width on every horizontal window resize.
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open(), chatWidthMode: .full)
        defer { workspace.close() }
        let messages = history(120, named: "Resize")
        workspace.connection.emit(.history(messages))
        workspace.settle()
        try workspace.assertVisible("Resize message 119")

        // 1. Anchored at tail: every window size keeps the final reply visible above the composer.
        for size in [NSSize(width: 900, height: 620), NSSize(width: 1280, height: 820),
                     NSSize(width: 820, height: 560), NSSize(width: 1080, height: 720)] {
            workspace.window.setContentSize(size)
            workspace.settle()
            try workspace.assertVisible("Resize message 119")
        }

        // 2. Scrolled up into history: resizing narrower, wider and shorter keeps the read message in view.
        let document = try XCTUnwrap(workspace.transcript)
        let scroll = try XCTUnwrap(document.enclosingScrollView)
        let clip = scroll.contentView
        let middleY = max(0, document.bounds.height * 0.45)
        clip.scroll(to: NSPoint(x: 0, y: middleY))
        scroll.reflectScrolledClipView(clip)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        workspace.settle()

        let viewportRect = clip.convert(clip.bounds, to: nil)
        let composer = try XCTUnwrap(workspace.composerField)
        let composerTop = composer.convert(composer.bounds, to: nil).maxY
        let anchoredRun = try XCTUnwrap(workspace.textRuns(in: document).first { run in
            guard !run.isHiddenOrHasHiddenAncestor, run.string.contains("Resize message ") else { return false }
            let frame = run.convert(run.bounds, to: nil)
            return !frame.isEmpty && frame.maxY <= viewportRect.maxY && frame.minY >= composerTop
        })
        let anchoredLabel = try XCTUnwrap(anchoredRun.string.components(separatedBy: "\n").last)
        XCTAssertTrue(anchoredLabel.hasPrefix("Resize message "))
        // The transcript holds the row at the top of the viewport in place. A tall reply is one text run that does
        // not fit the viewport, so the message found can sit under one, near the composer: read it from the top.
        let found = anchoredRun.convert(anchoredRun.bounds, to: nil)
        var origin = clip.bounds.origin
        origin.y += (viewportRect.maxY - 32 - found.maxY) * (clip.isFlipped ? 1 : -1)
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        workspace.settle()
        try workspace.assertVisible(anchoredLabel)

        for size in [NSSize(width: 820, height: 560), NSSize(width: 1280, height: 820),
                     NSSize(width: 920, height: 640), NSSize(width: 1080, height: 720)] {
            workspace.window.setContentSize(size)
            workspace.settle()
            // The anchored message must remain inside the scroll viewport across width reflows (no scroll jump).
            let currentViewport = clip.convert(clip.bounds, to: nil)
            let visibleRun = workspace.textRuns(in: document).first {
                !$0.isHiddenOrHasHiddenAncestor && $0.string.contains(anchoredLabel)
            }
            let run = try XCTUnwrap(visibleRun, "Anchored ‘\(anchoredLabel)’ jumped out of view at window size \(size).")
            let rect = run.convert(run.bounds, to: nil)
            XCTAssertTrue(rect.intersects(currentViewport),
                          "Anchored ‘\(anchoredLabel)’ at \(rect) jumped outside viewport \(currentViewport) at size \(size).")
        }
    }

    func testScrollingUpKeepsVisibleRowStableAndNonLiveScrollDetachesFromTail() throws {
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open())
        defer { workspace.close() }
        let messages = history(120, named: "Scroll")
        workspace.connection.emit(.history(messages))
        workspace.settle()
        try workspace.assertVisible("Scroll message 119")

        let document = try XCTUnwrap(workspace.transcript)
        let scroll = try XCTUnwrap(document.enclosingScrollView)
        let clip = scroll.contentView

        // Simulate a scrollbar drag / PageUp (boundsDidChange without didLiveScrollNotification).
        clip.scroll(to: NSPoint(x: 0, y: max(0, clip.bounds.origin.y - 600)))
        scroll.reflectScrolledClipView(clip)
        workspace.settle()

        // New streamed text must NOT yank the reader back to the bottom after a non-live scroll.
        let originBeforePartial = clip.bounds.origin.y
        workspace.connection.emit(.partial("Streamed chunk while reading history"))
        workspace.settle()
        XCTAssertEqual(clip.bounds.origin.y, originBeforePartial, accuracy: 1.0,
                       "Streaming should not move a transcript detached by a scrollbar scroll.")

        // Scroll up multiple steps into previously unmounted rows and verify mounted row count stays bounded.
        for _ in 0..<8 {
            let nextY = max(0, clip.bounds.origin.y - 300)
            clip.scroll(to: NSPoint(x: 0, y: nextY))
            scroll.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            workspace.settle()
        }
        let visibleMountedRows = Set(workspace.textRuns(in: document).compactMap {
            $0.isHiddenOrHasHiddenAncestor || $0.owner == nil ? nil : $0.start.row
        })
        XCTAssertLessThan(visibleMountedRows.count, 30, "Only rows near the viewport should stay mounted during scroll.")
        XCTAssertGreaterThan(visibleMountedRows.count, 0)
    }

    func testSendingWhileReadingHistoryFollowsTheTurnUntilTheNextUserScroll() throws {
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open())
        defer { workspace.close() }
        workspace.connection.emit(.history(history(30, named: "Earlier")))
        workspace.settle()
        try workspace.scrollToStart()
        try workspace.assertVisible("Earlier message 0")

        _ = try workspace.send("Follow this new question")
        try workspace.assertVisible("Follow this new question")
        workspace.connection.emit(.partial("First line of the reply"))
        workspace.settle()
        try workspace.assertVisible("First line of the reply")

        try workspace.scrollToStart()
        workspace.connection.emit(.partial("First line of the reply\n\nAnother line arrived"))
        workspace.settle()
        try workspace.assertVisible("Earlier message 0")

        workspace.model.draft = "Queue a follow-up"
        workspace.model.queueDraft()
        workspace.settle()
        XCTAssertEqual(workspace.model.queuedMessages.last?.text, "Queue a follow-up")
        try workspace.assertVisible("Another line arrived")
    }

    func testSideChatModelCommandOpensPickerWithoutSending() throws {
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open())
        defer { workspace.close() }
        workspace.model.startSideChat(in: workspace.thread.id)
        let scope = try XCTUnwrap(workspace.model.sideChatToOpen?.scope)
        workspace.connection.emit(.ready([]))
        workspace.settle()
        let field = try XCTUnwrap(workspace.composerField("side-chat-composer"))
        XCTAssertTrue(workspace.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.insertText("/model", replacementRange: editor.selectedRange())
        workspace.settle()
        try workspace.pressReturn(in: editor)
        XCTAssertEqual(workspace.model.sideChat(scope)?.draft, "")
        XCTAssertTrue(workspace.connection.prompts.isEmpty)
        XCTAssertEqual(T3PopupStack.depth(in: workspace.window), 1)
    }

    func testSideChatEnablesSendAndUpdatesTheSelectableReply() throws {
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open())
        defer { workspace.close() }
        workspace.defaults.set(ComposerSendShortcut.commandForMultiline.rawValue, forKey: ComposerSendShortcut.key)
        workspace.model.startSideChat(in: workspace.thread.id)
        let scope = try XCTUnwrap(workspace.model.sideChatToOpen?.scope)
        workspace.connection.emit(.ready([]))
        workspace.settle()
        let field = try XCTUnwrap(workspace.composerField("side-chat-composer"))
        XCTAssertTrue(workspace.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        func sendButtonPixels() throws -> Data {
            let host = workspace.host
            let frame = field.convert(field.bounds, to: host)
            let top = host.isFlipped ? frame.maxY + 2 : frame.minY - 38
            let rect = NSRect(x: frame.maxX - 45, y: top, width: 48, height: 36)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: rect))
            host.cacheDisplay(in: rect, to: bitmap)
            return Data(bytes: try XCTUnwrap(bitmap.bitmapData), count: bitmap.bytesPerRow * bitmap.pixelsHigh)
        }
        let disabled = try sendButtonPixels()
        for character in "Check this" {
            editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        workspace.settle()
        XCTAssertEqual(workspace.model.sideChat(scope)?.draft, "Check this")
        XCTAssertNotEqual(try sendButtonPixels(), disabled, "Send should turn on.")
        editor.selectAll(nil)
        editor.insertText("", replacementRange: editor.selectedRange())
        workspace.settle()
        XCTAssertEqual(try sendButtonPixels(), disabled, "Send should turn off.")
        editor.insertText("Check this", replacementRange: editor.selectedRange())
        try workspace.pressReturn(in: editor, modifiers: .shift)
        editor.insertText("and this", replacementRange: editor.selectedRange())
        try workspace.pressReturn(in: editor)
        editor.insertText("together", replacementRange: editor.selectedRange())
        XCTAssertEqual(workspace.model.sideChat(scope)?.draft, "Check this\nand this\ntogether")
        XCTAssertTrue(workspace.connection.prompts.isEmpty)

        let file = workspace.model.root.appending(path: "notes.txt")
        try Data("From the side chat".utf8).write(to: file)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setString(file.absoluteString, forType: .fileURL))
        XCTAssertTrue(editor.readSelection(from: board, type: .fileURL))
        workspace.settle()
        XCTAssertTrue(workspace.model.composerAttachments.isEmpty)
        try workspace.pressReturn(in: editor, modifiers: .command)
        XCTAssertEqual(workspace.connection.prompts.count, 1)
        let prompt = try XCTUnwrap(workspace.connection.prompts.first)
        XCTAssertEqual(prompt.text, "Check this\nand this\ntogether")
        XCTAssertEqual(prompt.attachments?.first?.payload?.text, "From the side chat")
        for reply in ["First chunk", "First chunk and another"] {
            workspace.connection.emit(.partial(reply))
            workspace.settle()
            let row = try XCTUnwrap(workspace.textRuns(in: workspace.host).first { $0.string == reply })
            XCTAssertEqual(row.owner?.surface?.document?.partial, reply)
        }
    }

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
        func compose(_ text: String) {
            editor.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            workspace.settle()
        }
        let empty = field.frame.height
        compose("長い")
        let japanese = String(repeating: "長い文章を入力しています。", count: 20)
        compose(japanese)
        XCTAssertTrue(editor.hasMarkedText())
        XCTAssertEqual(workspace.model.draft, "")
        XCTAssertGreaterThan(field.frame.height, empty, "The composer should grow before conversion is committed.")
        compose("短い")
        XCTAssertEqual(field.frame.height, empty, "Shortening the marked text should shrink the composer.")
        compose("")
        editor.unmarkText()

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

    func testScrollingALongDraftRevealsBothEndsWithoutMovingTheCaretOrHistory() throws {
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open())
        defer { workspace.close() }
        workspace.connection.emit(.history(history(30, named: "Earlier")))
        workspace.settle()
        let field = try XCTUnwrap(workspace.composerField)
        XCTAssertTrue(workspace.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        let draft = (0..<24).map { "Paragraph \($0) " + String(repeating: "wrapped words ", count: 8) }
            .joined(separator: "\n") + "\nEnd of draft."
        editor.insertText(draft, replacementRange: editor.selectedRange())
        workspace.settle()
        let caret = NSRange(location: draft.utf16.count, length: 0)
        XCTAssertEqual(editor.selectedRange(), caret)
        let height = field.frame.height
        let historyClip = try XCTUnwrap(workspace.transcript?.enclosingScrollView?.contentView)
        let historyOrigin = historyClip.bounds.origin
        let layout = try XCTUnwrap(editor.layoutManager)
        let container = try XCTUnwrap(editor.textContainer)
        func isVisible(_ text: String) -> Bool {
            let range = (editor.string as NSString).range(of: text)
            guard range.location != NSNotFound else { return false }
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            let rect = layout.boundingRect(forGlyphRange: glyphs, in: container)
                .offsetBy(dx: editor.textContainerOrigin.x, dy: editor.textContainerOrigin.y)
            let viewport = editor.visibleRect.intersection(editor.convert(field.bounds, from: field))
            return !rect.isEmpty && viewport.contains(rect)
        }
        func scroll(_ delta: Int32, units: CGScrollEventUnit) throws {
            let center = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: workspace.host.superview)
            let target = try XCTUnwrap(workspace.host.hitTest(center))
            let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 1,
                                              wheel1: delta, wheel2: 0, wheel3: 0))
            let wheel = try XCTUnwrap(NSEvent(cgEvent: event))
            for _ in 0..<40 { target.scrollWheel(with: wheel) }
            workspace.settle()
        }

        try scroll(3, units: .line)
        XCTAssertTrue(isVisible("Paragraph 0"), "Scrolling up should reveal the beginning of the draft.")
        XCTAssertFalse(isVisible("End of draft."))
        XCTAssertEqual(editor.selectedRange(), caret)
        XCTAssertEqual(historyClip.bounds.origin, historyOrigin)
        try scroll(-80, units: .pixel)
        XCTAssertTrue(isVisible("End of draft."), "Scrolling down should reveal the end of the draft.")
        XCTAssertFalse(isVisible("Paragraph 0"))
        XCTAssertEqual(editor.selectedRange(), caret)
        XCTAssertEqual(historyClip.bounds.origin, historyOrigin)
        XCTAssertEqual(workspace.model.draft, draft)
        XCTAssertEqual(field.frame.height, height)

        XCTAssertTrue(workspace.window.makeFirstResponder(nil))
        let responder = try XCTUnwrap(workspace.window.firstResponder)
        try scroll(3, units: .line)
        XCTAssertTrue(workspace.window.firstResponder === responder)
    }

    /// AppKit shows a text field's editor in a clip view that follows the caret and takes no wheel, and draws the
    /// text from its first line again once the editor has gone, as it goes when a click on the transcript takes
    /// the keyboard. A draft longer than the composer scrolls under the wheel and stays where it was scrolled to,
    /// with the keyboard and without it.
    func testALongDraftScrollsAndKeepsItsPlaceWithoutTheKeyboard() throws {
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open())
        defer { workspace.close() }
        let field = try XCTUnwrap(workspace.composerField as? ComposerTextField.Field, "The composer field is missing.")
        // A paragraph that wraps, Japanese text and a mention: each is drawn the same with the editor and without.
        let link = ThreadLink(workspaceID: UUID(), root: URL(fileURLWithPath: "/tmp/project"), projectID: UUID(),
                              threadID: UUID()).text
        let draft = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 40)
            + "\n" + String(repeating: "これは長い下書きです。", count: 30)
            + "\nSee \(ComposerThreadMention.text(title: "Fix the login", link: link)) for more\n"
            + String(repeating: "tail words here ", count: 80)
        workspace.model.draft = draft
        workspace.settle()
        XCTAssertTrue(field.stringValue.contains("\u{FFFC}"), "The draft's mention is not shown as one.")
        // The wheel's events go to the view under the pointer.
        let centre = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: workspace.host.superview)
        XCTAssertEqual(workspace.host.hitTest(centre)?.isDescendant(of: field), true, "The composer is covered.")

        // Without the keyboard, which the composer of an opened thread has.
        XCTAssertTrue(workspace.window.makeFirstResponder(nil))
        workspace.settle()
        XCTAssertNil(field.currentEditor())
        XCTAssertEqual(field.scrollOffset, 0)
        field.scrollWheel(with: try wheel(-60))
        XCTAssertEqual(field.scrollOffset, 60, accuracy: 0.5, "The wheel did not scroll the draft.")
        field.scrollWheel(with: try wheel(200))
        XCTAssertEqual(field.scrollOffset, 0, "The draft scrolled past its first line.")
        field.scrollWheel(with: try wheel(-60))
        let nearTop = try pixels(of: field)

        // The keyboard comes and the editor shows the same lines.
        XCTAssertTrue(workspace.window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        workspace.settle()
        XCTAssertEqual(field.scrollOffset, 60, accuracy: 0.5, "The editor started somewhere else.")
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(try pixels(of: field) == nearTop, "The editor shows other lines than the field did.")

        // The wheel scrolls the editor, here to the line with the mention.
        let layout = try XCTUnwrap(editor.layoutManager)
        let mention = layout.glyphIndexForCharacter(at: (editor.string as NSString).range(of: "\u{FFFC}").location)
        let place = (layout.lineFragmentRect(forGlyphAt: mention, effectiveRange: nil).minY - 20).rounded()
        editor.scrollWheel(with: try wheel(Int32(field.scrollOffset - place)))
        workspace.settle()
        XCTAssertEqual(field.scrollOffset, place, accuracy: 0.5, "The wheel did not scroll the editor.")
        let editing = try pixels(of: field)
        XCTAssertFalse(editing == nearTop)

        // The keyboard goes, as it does when a click on the transcript's text takes it.
        XCTAssertTrue(workspace.window.makeFirstResponder(nil))
        workspace.settle()
        XCTAssertNil(field.currentEditor())
        XCTAssertEqual(field.scrollOffset, place, accuracy: 0.5, "The draft went back to its first line.")
        XCTAssertTrue(try pixels(of: field) == editing, "The draft is not drawn as the editor showed it.")

        // It scrolls on from there, as far as its last line, where the editor ends too.
        field.scrollWheel(with: try wheel(-100_000))
        let end = field.scrollOffset
        XCTAssertGreaterThan(end, place)
        let resting = try pixels(of: field)
        XCTAssertTrue(workspace.window.makeFirstResponder(field))
        workspace.settle()
        XCTAssertEqual(field.scrollOffset, end, accuracy: 0.5, "The editor does not end where the draft ends.")
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(try pixels(of: field) == resting, "The editor shows other lines than the field did.")
        editor.scrollWheel(with: try wheel(-100))
        XCTAssertEqual(field.scrollOffset, end, accuracy: 0.5, "The draft scrolled past its last line.")
        // A mouse wheel counts lines.
        let line = ceil(NSLayoutManager().defaultLineHeight(for: try XCTUnwrap(field.font)))
        editor.scrollWheel(with: try wheel(2, units: .line))
        XCTAssertEqual(field.scrollOffset, end - 2 * line, accuracy: 0.5)

        // Another draft starts at its first line, and the editor of this far longer one starts where it was left too.
        XCTAssertTrue(workspace.window.makeFirstResponder(nil))
        workspace.settle()
        XCTAssertGreaterThan(field.scrollOffset, 0)
        workspace.model.draft = Self.longDraft
        // The model is quiet about a draft whose facts stay as they were, since typing is what changes it so.
        workspace.model.objectWillChange.send()
        workspace.settle()
        XCTAssertEqual(field.scrollOffset, 0, "Another draft was shown from the place the last one was left at.")
        field.scrollWheel(with: try wheel(-100_000))
        let far = field.scrollOffset
        XCTAssertGreaterThan(far, end)
        let long = try pixels(of: field)
        XCTAssertTrue(workspace.window.makeFirstResponder(field))
        XCTAssertEqual(field.scrollOffset, far, accuracy: 0.5, "The editor of a long draft started somewhere else.")
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(try pixels(of: field) == long, "The editor shows other lines of a long draft than the field did.")

        // A draft that fits leaves the wheel to the views behind the composer.
        XCTAssertTrue(workspace.window.makeFirstResponder(nil))
        workspace.settle()
        workspace.model.draft = "A short draft"
        workspace.model.objectWillChange.send()
        workspace.settle()
        XCTAssertFalse(field.scrollText(with: try wheel(-60)))
        XCTAssertEqual(field.scrollOffset, 0)
    }

    /// A click into a draft that was scrolled starts the editor at the lines the field showed, so the caret goes to
    /// the line under the pointer. The draft is one the editor lays out bit by bit.
    func testAClickLandsOnTheLineAScrolledDraftShows() throws {
        let workspace = try OffscreenWorkspace(session: DesignSnapshotSession.open())
        defer { workspace.close() }
        let field = try XCTUnwrap(workspace.composerField as? ComposerTextField.Field, "The composer field is missing.")
        XCTAssertTrue(workspace.window.makeFirstResponder(nil))
        workspace.settle()
        workspace.model.draft = Self.longDraft
        workspace.settle()
        XCTAssertNil(field.currentEditor())
        field.scrollWheel(with: try wheel(-2000))
        XCTAssertEqual(field.scrollOffset, 2000, accuracy: 0.5)
        let resting = try pixels(of: field)

        // The button goes up at once, which ends the editor's tracking of the pointer.
        let pointer = NSPoint(x: 30, y: 60)
        func mouse(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: field.convert(pointer, to: nil), modifierFlags: [],
                                             timestamp: 0, windowNumber: workspace.window.windowNumber, context: nil,
                                             eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        NSApp.postEvent(try mouse(.leftMouseUp), atStart: true)
        field.mouseDown(with: try mouse(.leftMouseDown))
        workspace.settle()
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, "The click did not start editing.")
        XCTAssertEqual(field.scrollOffset, 2000, accuracy: 0.5, "The click moved the draft.")
        let caret = editor.selectedRange()
        XCTAssertEqual(caret.length, 0)
        let layout = try XCTUnwrap(editor.layoutManager)
        let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: caret.location),
                                           effectiveRange: nil)
        let shown = 2000 + pointer.y
        XCTAssertTrue(line.minY <= shown && shown < line.maxY,
                      "The caret is on the line at \(line.minY), the pointer on the one at \(shown).")

        XCTAssertTrue(workspace.window.makeFirstResponder(nil))
        workspace.settle()
        XCTAssertTrue(try pixels(of: field) == resting, "The draft moved when the click's editor went.")
    }

    /// Ten paragraphs of some forty lines each, about 31 KB.
    private static let longDraft = String(
        repeating: String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 70) + "\n", count: 10)

    /// A wheel event as a trackpad sends it, in points, or as a mouse wheel does, in lines.
    private func wheel(_ delta: Int32, units: CGScrollEventUnit = .pixel) throws -> NSEvent {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 1, wheel1: delta,
                                          wheel2: 0, wheel3: 0))
        return try XCTUnwrap(NSEvent(cgEvent: event))
    }

    /// What `view` shows, the views in it included.
    private func pixels(of view: NSView) throws -> Data {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return Data(bytes: try XCTUnwrap(bitmap.bitmapData), count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }
}

/// The workspace view with a controllable worker, drawn in a window that is never shown.
@MainActor private final class OffscreenWorkspace {
    let model: WorkspaceModel
    let host: NSView
    let window: NSWindow
    let thread: Conversation
    let secondThread: Conversation
    private let root: URL
    let defaults: UserDefaults
    private let suite: String
    private var connections: [Connection] = []

    var connection: Connection { connections[connections.count - 1] }

    init(session: DesignSnapshotSession, chatWidthMode: ChatWidth = .comfortable) throws {
        root = FileManager.default.temporaryDirectory.appending(path: "typing-layout-\(UUID().uuidString)")
        let folder = root.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        thread = Conversation(id: UUID(), title: "Sent thread", lastActiveAt: Date().addingTimeInterval(-600), isDraft: false)
        secondThread = Conversation(id: UUID(), title: "Other thread", isDraft: false)
        let project = Project(id: UUID(), path: folder.path, title: "project", conversations: [thread, secondThread],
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
        let hosting = NSHostingView(rootView: WorkspaceView(model: model, chatWidthMode: chatWidthMode,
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
        connection.emit(.ready([ChatMessage(id: "u1", role: .user, text: "First question"),
                                ChatMessage(id: "a1", role: .assistant, text: "First answer:\n\n```sh\nswift test\n```\n\n| a | b |\n| --- | --- |\n| 1 | 2 |")],
                               supportsImages: false))
        settle()
        XCTAssertEqual(model.phase, .ready, "The thread did not open.")
    }

    func close() {
        window.close()
        model.terminate()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    /// Sends `text` from the composer and has the worker record it, which leaves the turn running.
    func send(_ text: String) throws -> SendPrompt {
        let history = model.messages
        model.draft = text
        model.send()
        let prompt = try XCTUnwrap(connection.prompts.last, "The prompt did not reach the worker.")
        connection.emit(.history(history + [ChatMessage(id: prompt.turnID.uuidString, role: .user, text: prompt.text)]))
        settle()
        XCTAssertEqual(model.phase, .running)
        return prompt
    }

    func scrollToStart() throws {
        let document = try XCTUnwrap(transcript)
        let scroll = try XCTUnwrap(document.enclosingScrollView)
        let top = document.isFlipped ? document.bounds.minY : document.bounds.maxY - scroll.contentView.bounds.height
        scroll.contentView.scroll(to: NSPoint(x: 0, y: top))
        scroll.reflectScrolledClipView(scroll.contentView)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        settle()
    }

    func textRuns(in view: NSView) -> [TranscriptRunView] {
        if let run = view as? TranscriptRunView { return [run] }
        return view.subviews.flatMap(textRuns)
    }

    /// Only glyphs inside the scroll viewport and above the floating composer can be read.
    func assertVisible(_ text: String, highlighted: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws {
        let document = try XCTUnwrap(transcript)
        let clip = try XCTUnwrap(document.enclosingScrollView?.contentView)
        let composer = try XCTUnwrap(composerField)
        let run = textRuns(in: document).first {
            !$0.isHiddenOrHasHiddenAncestor && $0.string.contains(text) && (!highlighted || $0.findHighlight != nil)
        }
        guard let run else {
            return XCTFail("Could not see text ‘\(text)’.", file: file, line: line)
        }
        let layout = try XCTUnwrap(run.layoutManager)
        let container = try XCTUnwrap(run.textContainer)
        let range = (run.string as NSString).range(of: text)
        let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let bounds = layout.boundingRect(forGlyphRange: glyphs, in: container)
            .offsetBy(dx: run.textContainerOrigin.x, dy: run.textContainerOrigin.y)
        let rect = run.convert(bounds, to: nil)
        let viewport = clip.convert(clip.bounds, to: nil)
        let composerInset = try XCTUnwrap(run.owner?.surface?.bottomInset)
        let composerTop = max(composer.convert(composer.bounds, to: nil).maxY, viewport.minY + composerInset)
        XCTAssertTrue(!rect.isEmpty && viewport.contains(rect) && rect.minY >= composerTop,
                      "‘\(text)’ at \(rect) must be visible above the composer (y ≥ \(composerTop)) in \(viewport).", file: file, line: line)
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
        composerField("composer")
    }

    func pressReturn(in editor: NSTextView, modifiers: NSEvent.ModifierFlags = []) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: UInt16(kVK_Return)))
        editor.keyDown(with: event)
        settle()
    }

    func composerField(_ identifier: String) -> NSTextField? {
        func find(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.accessibilityIdentifier() == identifier { return field }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(host)
    }

    /// Runs the main run loop until the view stops working, as WorkspacePerformanceTests does.
    @discardableResult func settle() -> Bool {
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
        return quiet == 3
    }

    @MainActor final class Connection: PiConnection {
        var onEvent: ((PiEvent) -> Void)?
        var onClose: (() -> Void)?
        private(set) var prompts: [SendPrompt] = []
        func send(_ command: any Encodable) throws {
            if let prompt = command as? SendPrompt { prompts.append(prompt) }
        }

        func emit(_ event: PiEvent) {
            onEvent?(event)
        }

        func close() {
            onEvent = nil
            onClose = nil
        }
    }
}

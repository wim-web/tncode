import AppKit
import SwiftUI
import XCTest
@testable import tncode

@MainActor
final class TranscriptSelectionTests: XCTestCase {
    func testHeightEstimateAndHeightCacheRespectMessageShapesAndEviction() {
        let short = ChatMessage(id: "u1", role: .user, text: "Hi")
        let longAssistant = ChatMessage(id: "a1", role: .assistant, text: """
        ## Heading

        \(String(repeating: "日本語と English の混在した長い説明文です。", count: 16))

        ```swift
        let a = 1
        let b = 2
        let c = a + b
        ```
        """)
        let progress = ChatMessage(id: "p1", role: .assistant, text: String(repeating: "Hidden ", count: 200), isProgress: true)
        let shortH = TranscriptViewport.estimatedHeight(of: short, width: 700)
        let longH = TranscriptViewport.estimatedHeight(of: longAssistant, width: 700)
        let narrowLongH = TranscriptViewport.estimatedHeight(of: longAssistant, width: 320)
        let progressH = TranscriptViewport.estimatedHeight(of: progress, width: 700)
        XCTAssertGreaterThan(longH, shortH * 3)
        XCTAssertGreaterThan(narrowLongH, longH)
        XCTAssertEqual(progressH, 44)

        let cache = TranscriptHeightCache(capacity: 2)
        let t1 = UUID(), t2 = UUID(), t3 = UUID()
        cache.save(["m1": 120], width: 700, for: t1)
        cache.save(["m2": 240], width: 700, for: t2)
        XCTAssertEqual(cache.entry(for: t1)?.heights["m1"], 120)
        cache.save(["m3": 360], width: 700, for: t3)
        XCTAssertNil(cache.entry(for: t1))
        XCTAssertEqual(cache.entry(for: t2)?.heights["m2"], 240)
        XCTAssertEqual(cache.entry(for: t3)?.heights["m3"], 360)
    }

    func testFollowingNewContentTracksUserScrollsInTheOpenTranscript() throws {
        _ = NSApplication.shared
        let owner = TranscriptSelectionController()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func transcript(thread: UUID, partial: String) -> some View {
            ScrollView {
                LazyVStack {
                    Color.clear.frame(height: 900)
                }
                .background {
                    TranscriptSelectionSurface(owner: owner, thread: thread, bottomInset: 0, pasteboard: board,
                                               document: .init(messages: [], partial: partial, expandedProgress: []))
                }
            }
        }
        let thread = UUID()
        let host = NSHostingView(rootView: transcript(thread: thread, partial: "Hello"))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(owner.surface?.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        // A windowless SwiftUI scroll view creates the native views but leaves their frames at zero.
        scroll.frame = host.bounds
        document.setFrameSize(NSSize(width: 300, height: 900))

        func userScroll(_ distance: CGFloat) {
            let bottom = document.bounds.maxY - scroll.contentView.bounds.height
            let y = document.isFlipped ? bottom - distance : document.bounds.minY + distance
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        }
        userScroll(80)
        XCTAssertTrue(owner.holdsScrollPosition)
        host.rootView = transcript(thread: thread, partial: "Hello world")
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(owner.holdsScrollPosition)
        userScroll(2)
        XCTAssertTrue(owner.holdsScrollPosition)
        userScroll(0)
        XCTAssertFalse(owner.holdsScrollPosition)
        userScroll(2)
        XCTAssertFalse(owner.holdsScrollPosition)

        document.setFrameSize(NSSize(width: 300, height: 1100))
        XCTAssertGreaterThan(document.bounds.height, 900)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: NSScrollView())
        XCTAssertFalse(owner.holdsScrollPosition)
        userScroll(100)
        host.rootView = transcript(thread: UUID(), partial: "")
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(owner.holdsScrollPosition)
    }

    func testCopiesVisibleRangeInEitherDirectionIncludingOffscreenRows() {
        let messages: [ChatMessage] = [
            .init(id: "q", role: .user, text: "前🇯🇵質問"),
            .init(id: "progress", role: .assistant, text: "Hidden", isProgress: true),
            .init(id: "a", role: .assistant, text: """
            ## **Answer**

            - [site](https://example.org)
            - next

            | yes | no |
            | --- | --- |
            | A | B |

            ```swift
            let a = "**literal**"
            ```
            """)
        ]
        var document = TranscriptSelectionDocument(messages: messages, partial: "Last **reply**", expandedProgress: [])
        let first = TranscriptTextPosition(row: 0, offset: 1)
        let last = TranscriptTextPosition(row: 3, offset: 4)
        let forward = TranscriptDragRange(anchor: first, extent: last)
        let backward = TranscriptDragRange(anchor: last, extent: first)
        let expected = "🇯🇵質問\n\nAnswer\n\n• site\n• next\n\nyes\tno\nA\tB\n\nlet a = \"**literal**\"\n\nLast"
        XCTAssertEqual(forward.text(partsForRow: document.parts), expected)
        XCTAssertEqual(backward.text(partsForRow: document.parts), expected)
        document = .init(messages: messages, partial: "", expandedProgress: ["progress"])
        XCTAssertTrue(forward.text(partsForRow: document.parts).contains("\n\nHidden\n\n"))
    }

    func testResponderSelectAllAndCopySkipCollapsedProgress() {
        let doc = TranscriptSelectionDocument(messages: [.init(id: "1", role: .assistant, text: "Hidden", isProgress: true),
                                                        .init(id: "2", role: .assistant, text: "**Visible** reply")],
                                              partial: "More", expandedProgress: [])
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let owner = TranscriptSelectionController()
        let responder = TranscriptSelectionSurface.View()
        owner.surface = responder
        responder.owner = owner
        responder.document = doc
        responder.pasteboard = board
        responder.selectAll(nil)
        responder.copy(nil)
        XCTAssertEqual(board.string(forType: .string), "Visible reply\n\nMore")
    }

    func testEmptyRangeAndExtentAtGraphemeBoundaryExcludeNextCharacter() {
        let document = TranscriptSelectionDocument(messages: [.init(id: "u", role: .user, text: "a🇯🇵b")],
                                                  partial: "👩🏽‍💻 result", expandedProgress: [])
        let caret = TranscriptTextPosition(row: 0, offset: 1)
        XCTAssertEqual(TranscriptDragRange(anchor: caret, extent: caret).text(partsForRow: document.parts), "")
        XCTAssertEqual(TranscriptDragRange(anchor: caret, extent: .init(row: 1)).text(partsForRow: document.parts), "🇯🇵b\n\n")
    }

    func testStreamingAppendPreservesSelectedPrefixAndReplacementInvalidatesIt() {
        let messages: [ChatMessage] = [.init(id: "a", role: .assistant, text: "Earlier")]
        let old = TranscriptSelectionDocument(messages: messages, partial: "End now", expandedProgress: [])
        let range = TranscriptDragRange(anchor: .init(row: 0, offset: 2), extent: .init(row: 1, offset: 3))
        let appended = TranscriptSelectionDocument(messages: messages, partial: "End now and later", expandedProgress: [])
        XCTAssertTrue(appended.preserves(range, from: old))
        let settled = TranscriptSelectionDocument(messages: messages + [.init(id: "final", role: .assistant, text: "End now and later")],
                                                 partial: "", expandedProgress: [])
        XCTAssertTrue(settled.preserves(range, from: old))
        let replaced = TranscriptSelectionDocument(messages: messages + [.init(id: "p", role: .assistant, text: "Progress", isProgress: true)],
                                                  partial: "", expandedProgress: [])
        XCTAssertFalse(replaced.preserves(range, from: old))
        let stable = TranscriptDragRange(anchor: .init(row: 0), extent: .init(row: 0, offset: 3))
        XCTAssertTrue(replaced.preserves(stable, from: old))
    }

    func testMarkdownUsesSizedTextRunsForProseCodeAndTable() throws {
        _ = NSApplication.shared
        let body = String(repeating: "wrapped prose ", count: 12)
        let host = NSHostingView(rootView: ChatMarkdownView(text: body + "\n\n```\ncode()\n```\n\n| A | B |\n| --- | --- |\n| C | D |"))
        host.frame = NSRect(x: 0, y: 0, width: 230, height: 800)
        host.layoutSubtreeIfNeeded()
        let runs = textRuns(in: host)
        let prose = try XCTUnwrap(runs.first { $0.string == body.trimmingCharacters(in: .whitespaces) })
        let code = try XCTUnwrap(runs.first { $0.string == "code()" })
        XCTAssertGreaterThan(prose.frame.height, code.frame.height * 2)
        XCTAssertGreaterThan(code.frame.width, 0)
        XCTAssertEqual(code.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, T3Typography().codeNSFont)
        // The table is one run, as wide as its two short columns and as tall as its two rows.
        let table = try XCTUnwrap(runs.first { $0.string == "A\tB\nC\tD" })
        XCTAssertTrue(table.frame.width > 0 && table.frame.width < 100)
        XCTAssertGreaterThan(table.frame.height, code.frame.height * 2)
    }

    func testMarkdownDisplaysImagePixelsBetweenReplyParagraphs() async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let square = ImageRenderer(content: Color(red: 1, green: 0, blue: 1).frame(width: 48, height: 48))
        let png = NSBitmapImageRep(cgImage: try XCTUnwrap(square.cgImage))
        try XCTUnwrap(png.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("tile.png"))

        let host = NSHostingView(rootView: ChatMarkdownView(text: "Before\n\n![Tile](tile.png)\n\nAfter")
            .environment(\.chatVisualizationDirectory, folder.path))
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 200)
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            let runs = textRuns(in: host)
            let before = try XCTUnwrap(runs.first { $0.string == "Before" })
            let after = try XCTUnwrap(runs.first { $0.string == "After" })
            let midY = (before.convert(before.bounds, to: host).midY + after.convert(after.bounds, to: host).midY) / 2
            let pixels = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: pixels)
            let y = Int(midY / host.bounds.height * CGFloat(pixels.pixelsHigh))
            for x in stride(from: 0, to: pixels.pixelsWide, by: 4) {
                if let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   color.redComponent > 0.9, color.greenComponent < 0.45, color.blueComponent > 0.9 { return }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("The magenta image never appeared between the surrounding paragraphs.")
    }

    func testSizingTranscriptTextPreservesWrappingBlankLinesAndSelection() {
        _ = NSApplication.shared
        let view = TranscriptRunView()
        view.frame = NSRect(x: 0, y: 0, width: 320, height: 180)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        for text in ["", "短い返答", String(repeating: "日本語 👩🏽‍💻 and wrapped text\n", count: 12) + "\n"] {
            view.setText(NSAttributedString(string: text, attributes: [
                .font: T3Typography().interfaceNSFont(size: T3Type.body), .paragraphStyle: paragraph
            ]))
            let selection = NSRange(location: 0, length: min(3, text.utf16.count))
            view.setSelectedRange(selection)
            let liveContainerSize = view.textContainer?.containerSize
            for width: CGFloat? in [112, 320, nil, 112] {
                let limit = width ?? .greatestFiniteMagnitude
                let bounds = view.attributedString().boundingRect(
                    with: CGSize(width: limit, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading])
                XCTAssertEqual(view.measuredSize(for: .init(width: width, height: nil)),
                               CGSize(width: min(limit, ceil(bounds.width)), height: ceil(bounds.height)))
            }
            XCTAssertEqual(view.textContainer?.containerSize, liveContainerSize)
            XCTAssertEqual(view.selectedRange(), selection)
        }
    }

    func testDraggingPastViewportScrollsAndCopiesThroughLastVisibleCharacter() async throws {
        try requireTestDesktop()
        _ = NSApplication.shared
        let messages: [ChatMessage] = (0..<30).map {
            .init(id: String($0), role: .assistant, text: "Message **\($0)** body")
        }
        let document = TranscriptSelectionDocument(messages: messages, partial: "", expandedProgress: [])
        let owner = TranscriptSelectionController()
        let threadID = UUID()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let host = NSHostingView(rootView: ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                ForEach(Array(messages.enumerated()), id: \.element.id) { row, message in
                    ChatMarkdownView(text: message.text)
                        .environment(\.transcriptSelectionRow, .init(owner: owner, index: row))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                TranscriptSelectionSurface(owner: owner, thread: threadID, bottomInset: 0, pasteboard: board, document: document)
            }
        })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 160),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let first = try XCTUnwrap(textRuns(in: host).first { $0.string == "Message 0 body" })
        let scroll = try XCTUnwrap(first.enclosingScrollView)
        let start = first.convert(NSPoint(x: first.bounds.minX, y: first.bounds.midY), to: nil)
        func mouse(_ type: NSEvent.EventType, at point: NSPoint) throws {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
        try mouse(.leftMouseDown, at: start)
        let viewport = scroll.contentView.convert(scroll.contentView.bounds, to: nil)
        try mouse(.leftMouseDragged, at: .init(x: start.x + 2, y: viewport.minY - 80))
        var last: TranscriptRunView?
        for _ in 0..<160 {
            host.layoutSubtreeIfNeeded()
            last = textRuns(in: host).first { $0.string == "Message 29 body" && !$0.visibleRect.isEmpty }
            if last != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let endView = try XCTUnwrap(last, "The drag should scroll without further mouse motion.")
        let end = endView.convert(NSPoint(x: endView.bounds.maxX, y: endView.visibleRect.midY), to: nil)
        try mouse(.leftMouseDragged, at: end)
        try mouse(.leftMouseUp, at: end)
        let edit = NSMenu()
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let commandC = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                     timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                     characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8))
        XCTAssertTrue(edit.performKeyEquivalent(with: commandC))
        XCTAssertEqual(board.string(forType: .string), messages.indices.map { "Message \($0) body" }.joined(separator: "\n\n"))
    }

    private func textRuns(in view: NSView) -> [TranscriptRunView] {
        if let run = view as? TranscriptRunView { return [run] }
        return view.subviews.flatMap(textRuns)
    }
}

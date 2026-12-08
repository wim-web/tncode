import AppKit
import Combine
import SwiftUI

/// Addresses follow reading order even when a lazy row has scrolled out of the view hierarchy.
struct TranscriptTextPosition: Comparable {
    let row: Int
    let block: Int
    let line: Int
    let cell: Int
    var offset: Int

    init(row: Int, block: Int = 0, line: Int = 0, cell: Int = 0, offset: Int = 0) {
        self.row = row
        self.block = block
        self.line = line
        self.cell = cell
        self.offset = offset
    }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.row, lhs.block, lhs.line, lhs.cell, lhs.offset) < (rhs.row, rhs.block, rhs.line, rhs.cell, rhs.offset)
    }
}

struct TranscriptSelectionPart {
    let start: TranscriptTextPosition
    let separator: String
    let text: String
}

/// A value snapshot keeps selection endpoints tied to the rows and rendered text they were picked from.
struct TranscriptSelectionDocument {
    let messages: [ChatMessage]
    let partial: String
    let expandedProgress: Set<String>
    var foundMessageID: String? = nil

    private enum Row: Equatable {
        case message(String, text: String, markdown: Bool)
        case partial(String)
    }

    private func content(at row: Int) -> Row? {
        guard messages.indices.contains(row) else { return row == messages.count && !partial.isEmpty ? .partial(partial) : nil }
        let message = messages[row]
        let found = message.id == foundMessageID
        guard message.isProgress != true || found || expandedProgress.contains(message.id), !message.text.isEmpty else { return nil }
        return .message(message.id, text: message.text, markdown: message.role == .assistant && !found)
    }

    func parts(forRow row: Int) -> [TranscriptSelectionPart] {
        let source: String
        switch content(at: row) {
        case .none: return []
        case .message(_, let text, false):
            let displayed = String(TranscriptText.rendered(text, role: messages[row].role).characters)
            return [.init(start: .init(row: row), separator: "\n\n", text: displayed)]
        case .message(_, let text, true), .partial(let text):
            source = text
        }
        let markdown = TranscriptText.displaySource(source, role: .assistant, format: .markdownBlocks)
        return ChatMarkdownBlock.parse(markdown).enumerated().flatMap { $1.selectionParts(row: row, block: $0) }
    }

    var fullRange: TranscriptDragRange? {
        let rows = 0...messages.count
        guard let first = rows.lazy.compactMap({ parts(forRow: $0).first }).first,
              let last = rows.reversed().lazy.compactMap({ parts(forRow: $0).last }).first else { return nil }
        var end = last.start
        end.offset = last.text.utf16.count
        return .init(anchor: first.start, extent: end)
    }

    func preserves(_ selection: TranscriptDragRange, from previous: Self) -> Bool {
        for row in min(selection.anchor.row, selection.extent.row)...max(selection.anchor.row, selection.extent.row) {
            let old = previous.content(at: row), new = content(at: row)
            guard old != new else { continue }
            guard case .partial(let before) = old else { return false }
            switch new {
            case .partial(let after), .message(_, let after, true):
                guard after.hasPrefix(before) else { return false }
            default: return false
            }
            // An appended Markdown delimiter can reformat earlier text in the streaming row.
            let last = max(selection.anchor, selection.extent)
            let prefix = TranscriptDragRange(anchor: .init(row: row), extent: last)
            if prefix.text(partsForRow: previous.parts(forRow:)) != prefix.text(partsForRow: parts(forRow:)) { return false }
        }
        return true
    }
}

struct TranscriptDragRange {
    let anchor: TranscriptTextPosition
    var extent: TranscriptTextPosition

    func within(_ start: TranscriptTextPosition, length: Int) -> NSRange? {
        var end = start
        end.offset += length
        let lower = min(anchor, extent), upper = max(anchor, extent)
        guard start <= upper, lower <= end else { return nil }
        let from = max(start, lower).offset
        return NSRange(location: from - start.offset, length: min(end, upper).offset - from)
    }

    func text(partsForRow: (Int) -> [TranscriptSelectionPart]) -> String {
        var result = ""
        var first = true
        for row in min(anchor.row, extent.row)...max(anchor.row, extent.row) {
            for part in partsForRow(row) {
                let string = part.text as NSString
                guard let range = within(part.start, length: string.length) else { continue }
                if !first { result += part.separator }
                first = false
                if range.length > 0 {
                    result += string.substring(with: string.rangeOfComposedCharacterSequences(for: range))
                }
            }
        }
        return result
    }
}

struct TranscriptSelectionRow {
    let owner: TranscriptSelectionController
    let index: Int
}

private struct TranscriptRowKey: EnvironmentKey {
    static let defaultValue: TranscriptSelectionRow? = nil
}

private struct TranscriptBlockKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    var transcriptSelectionRow: TranscriptSelectionRow? {
        get { self[TranscriptRowKey.self] }
        set { self[TranscriptRowKey.self] = newValue }
    }

    var transcriptBlock: Int {
        get { self[TranscriptBlockKey.self] }
        set { self[TranscriptBlockKey.self] = newValue }
    }
}

@MainActor
final class TranscriptSelectionController {
    weak var surface: TranscriptSelectionSurface.View?
    private let views = NSHashTable<TranscriptRunView>.weakObjects()
    private var range: TranscriptDragRange?
    private var press: (point: NSPoint, open: (() -> Void)?)?
    private var dragPoint: NSPoint?
    private var monitor: Any?
    private var timer: Timer?

    var hasSelection: Bool { range.map { $0.anchor != $0.extent } == true }
    var holdsScrollPosition: Bool { press != nil || hasSelection || surface?.followsLatest == false }

    func update(from previous: TranscriptSelectionDocument?, to current: TranscriptSelectionDocument) {
        if let range, let previous, !current.preserves(range, from: previous) { clear() }
    }

    func register(_ view: TranscriptRunView) {
        views.add(view)
        highlight(view)
    }

    func begin(_ event: NSEvent, in view: TranscriptRunView) {
        clear()
        guard let surface, let window = surface.window, window.makeFirstResponder(surface) else { return }
        let point = view.convert(event.locationInWindow, from: nil)
        let anchor = view.position(at: point)
        range = .init(anchor: anchor, extent: anchor)
        let open = view.link(at: point).flatMap { url -> (() -> Void)? in
            if PullRequestChatLink(url) != nil {
                guard let destination = PullRequestChatLink.destination(editing: false, modifiers: event.modifierFlags) else {
                    return nil
                }
                return { [weak surface] in surface?.pullRequestActions?.open(url, in: destination) }
            }
            // T3 Code's file link: a click shows the file in the right panel, a ⌘-click opens it in its own app.
            let external = event.modifierFlags.contains(.command)
            return { [weak surface] in
                ChatFileLink.open(url, directory: surface?.directory,
                                  openInWorkspace: { !external && surface?.openFile?($0) == true }) { surface?.openLink?($0) }
            }
        }
        press = (event.locationInWindow, open)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self, event.window === self.surface?.window else { return event }
            if event.type == .leftMouseDown {
                self.clear()
                return event
            }
            guard self.press != nil else { return event }
            self.track(event)
            return nil
        }
    }

    private func track(_ event: NSEvent) {
        guard let press else { return }
        let point = event.locationInWindow
        if event.type == .leftMouseUp {
            let open = dragPoint == nil ? press.open : nil
            if dragPoint != nil { extend(to: point) }
            endTracking()
            open?()
            return
        }
        if dragPoint == nil {
            guard hypot(point.x - press.point.x, point.y - press.point.y) >= 2 else { return }
            let timer = Timer(timeInterval: 1 / 30.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.scrollAndExtend() }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        dragPoint = point
        extend(to: point)
    }

    private func scrollAndExtend() {
        guard let point = dragPoint, let surface, let scroll = surface.enclosingScrollView else { return }
        let clip = scroll.contentView
        let visible = clip.convert(clip.bounds, to: nil)
        let top = visible.maxY - 16
        let bottom = min(top, visible.minY + surface.bottomInset + 16)
        let distance = max(0, point.y - top) - max(0, bottom - point.y)
        if distance != 0 {
            var bounds = clip.bounds
            let step = min(32, max(1, abs(distance) / 3))
            bounds.origin.y += (distance > 0 ? -step : step) * (clip.isFlipped ? 1 : -1)
            clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
            scroll.reflectScrolledClipView(clip)
        }
        extend(to: point)
    }

    private func extend(to point: NSPoint) {
        guard let surface, let window = surface.window, let clip = surface.enclosingScrollView?.contentView else { return }
        let viewport = clip.convert(clip.bounds, to: nil)
        let point = NSPoint(x: point.x, y: min(viewport.maxY, max(viewport.minY + surface.bottomInset, point.y)))
        var closest: (view: TranscriptRunView, point: NSPoint, dy: CGFloat, dx: CGFloat)?
        for view in views.allObjects where view.owner === self && view.window === window && !view.isHiddenOrHasHiddenAncestor {
            let rect = view.visibleRect.intersection(view.bounds)
            guard !rect.isEmpty else { continue }
            let local = view.convert(point, from: nil)
            let dx = max(0, rect.minX - local.x, local.x - rect.maxX)
            let dy = max(0, rect.minY - local.y, local.y - rect.maxY)
            if let closest, (closest.dy, closest.dx) <= (dy, dx) { continue }
            closest = (view, local, dy, dx)
        }
        guard let closest else { return }
        let extent = closest.view.position(at: closest.point)
        guard range?.extent != extent else { return }
        range?.extent = extent
        views.allObjects.forEach(highlight)
    }

    private func highlight(_ view: TranscriptRunView) {
        let length = view.string.utf16.count
        let selected = range?.within(view.start, length: length)
        view.showDragHighlight(selected)
    }

    func selectAll() {
        range = surface?.document?.fullRange
        views.allObjects.forEach(highlight)
    }

    func copy(to pasteboard: NSPasteboard) {
        guard let range, let document = surface?.document else { return }
        let text = range.text(partsForRow: document.parts(forRow:))
        guard !text.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    private func endTracking() {
        press = nil
        dragPoint = nil
        timer?.invalidate()
        timer = nil
    }

    func clear() {
        endTracking()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        range = nil
        views.allObjects.forEach(highlight)
    }
}

/// Owns Copy and mouse tracking for the lifetime of the transcript, including when the starting row is recycled.
struct TranscriptSelectionSurface: NSViewRepresentable {
    let owner: TranscriptSelectionController
    let thread: UUID
    let bottomInset: CGFloat
    let pasteboard: NSPasteboard
    let document: TranscriptSelectionDocument
    var tracksDocumentEnd = true

    func followingComposerSubmissions(_ submissions: PassthroughSubject<UUID, Never>) -> some SwiftUI.View {
        onReceive(submissions) { id in
            guard let surface = owner.surface, surface.thread == id else { return }
            surface.followAfterSubmission()
        }
    }

    final class View: NSView, NSUserInterfaceValidations {
        weak var owner: TranscriptSelectionController?
        var thread: UUID? {
            didSet { if thread != oldValue { followsLatest = true } }
        }
        private(set) var followsLatest = true
        private var tracksDocumentEnd = false
        private weak var observedDocument: NSView?
        private weak var observedClip: NSClipView?
        private var scrollPending = false
        var bottomInset: CGFloat = 0
        var pasteboard: NSPasteboard = .general
        var document: TranscriptSelectionDocument?
        var pullRequestActions: PullRequestLinkActions?
        var openLink: ((URL) -> Void)? { pullRequestActions?.openWorkspace }
        /// The thread's folder, which a relative file link is read against.
        var directory: String?
        var openFile: (@MainActor (ChatFileLink.Target) -> Bool)?
        override var acceptsFirstResponder: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleTailScroll()
        }

        func followAfterSubmission() {
            owner?.clear()
            followsLatest = true
            scheduleTailScroll()
        }

        fileprivate func updateTailTracking(enabled: Bool, openedThread: Bool) {
            let changed = tracksDocumentEnd != enabled
            tracksDocumentEnd = enabled
            if document?.foundMessageID != nil { followsLatest = false }
            if changed || openedThread { scheduleTailScroll() }
        }

        // SwiftUI can publish a reply before AppKit has installed its final height.
        // Follow changes to the actual document and viewport after the layout pass.
        private func scheduleTailScroll() {
            guard tracksDocumentEnd, !scrollPending else { return }
            scrollPending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scrollPending = false
                guard self.tracksDocumentEnd, self.owner?.surface === self,
                      let scroll = self.enclosingScrollView, let document = scroll.documentView else { return }
                self.observeSizes(document: document, clip: scroll.contentView)
                guard self.owner?.holdsScrollPosition == false else { return }
                let visible = scroll.documentVisibleRect
                guard visible.height > 0, document.bounds.height > visible.height else { return }
                let bottom = document.isFlipped ? document.bounds.maxY - 1 : document.bounds.minY
                let end = NSRect(x: visible.midX, y: bottom, width: 1, height: 1)
                if !visible.contains(end) { document.scrollToVisible(end) }
            }
        }

        @objc private func scrollGeometryChanged(_ notification: Notification) { scheduleTailScroll() }

        private func observeSizes(document: NSView, clip: NSClipView) {
            guard observedDocument !== document || observedClip !== clip else { return }
            let center = NotificationCenter.default
            for case let view? in [observedDocument, observedClip] {
                center.removeObserver(self, name: NSView.frameDidChangeNotification, object: view)
            }
            observedDocument = document
            observedClip = clip
            for view in [document, clip] {
                view.postsFrameChangedNotifications = true
                center.addObserver(self, selector: #selector(scrollGeometryChanged(_:)),
                                   name: NSView.frameDidChangeNotification, object: view)
            }
        }

        @objc func didLiveScroll(_ notification: Notification) {
            guard let scroll = notification.object as? NSScrollView, scroll === enclosingScrollView,
                  let document = scroll.documentView else { return }
            let visible = scroll.documentVisibleRect
            let distance = document.isFlipped ? document.bounds.maxY - visible.maxY : visible.minY - document.bounds.minY
            // Leave the bottom on a deliberate movement and rejoin it within a point of the end.
            followsLatest = distance <= (followsLatest ? 2 : 1)
        }

        override func selectAll(_ sender: Any?) { owner?.selectAll() }
        @objc func copy(_ sender: Any?) { owner?.copy(to: pasteboard) }

        func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
            item.action != #selector(copy(_:)) || owner?.hasSelection == true
        }

        override func resignFirstResponder() -> Bool {
            owner?.clear()
            return super.resignFirstResponder()
        }
    }

    func makeNSView(context: Context) -> View {
        let view = View()
        // A live scroll comes from the user. Layout changes as a reply grows must keep the current follow mode.
        NotificationCenter.default.addObserver(view, selector: #selector(View.didLiveScroll(_:)),
                                               name: NSScrollView.didLiveScrollNotification, object: nil)
        return view
    }

    func updateNSView(_ view: View, context: Context) {
        let openedThread = view.thread != thread
        if openedThread { owner.clear() }
        view.thread = thread
        view.owner = owner
        view.bottomInset = bottomInset
        view.pasteboard = pasteboard
        owner.update(from: view.document, to: document)
        view.document = document
        view.pullRequestActions = PullRequestLinkActions(environment: context.environment, pasteboard: pasteboard)
        view.directory = context.environment.chatVisualizationDirectory
        view.openFile = context.environment.openWorkspaceFile
        owner.surface = view
        view.updateTailTracking(enabled: tracksDocumentEnd, openedThread: openedThread)
    }

    static func dismantleNSView(_ view: View, coordinator: ()) {
        NotificationCenter.default.removeObserver(view, name: NSScrollView.didLiveScrollNotification, object: nil)
        NotificationCenter.default.removeObserver(view, name: NSView.frameDidChangeNotification, object: nil)
        if let owner = view.owner, owner.surface === view {
            owner.clear()
            owner.surface = nil
        }
    }
}

class TranscriptRunView: PullRequestLinkTextView {
    weak var owner: TranscriptSelectionController?
    var start = TranscriptTextPosition(row: 0)
    override var pullRequestActions: PullRequestLinkActions? { owner?.surface?.pullRequestActions }
    private var dragHighlight: NSRange?
    /// The current text's sizes by proposed width. SwiftUI proposes the same width many times over while it lays
    /// a transcript out, and each measurement lays out the whole text.
    private var measuredSizes: [CGFloat: CGSize] = [:]

    func measuredSize(for proposal: ProposedViewSize) -> CGSize {
        let width = min(proposal.width ?? .greatestFiniteMagnitude, .greatestFiniteMagnitude)
        if let size = measuredSizes[width] { return size }
        // The view's own container tracks its installed frame, which can differ from the proposed width.
        let container = NSTextContainer(containerSize: CGSize(width: max(1, width), height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        let storage = NSTextStorage(attributedString: attributedString())
        storage.addLayoutManager(layout)
        let size = withExtendedLifetime(storage) {
            layout.ensureLayout(for: container)
            return layout.usedRect(for: container).size
        }
        let measured = CGSize(width: min(width, ceil(size.width)), height: ceil(size.height))
        // A live resize proposes a new width at every step.
        if measuredSizes.count >= 4 { measuredSizes.removeAll() }
        measuredSizes[width] = measured
        return measured
    }

    /// Replaces the text. Every change to it comes through here, so no size measured for the old text is reused.
    func setText(_ text: NSAttributedString, trackPullRequests: Bool = true) {
        textStorage?.setAttributedString(text)
        measuredSizes.removeAll()
        var hasPullRequest = false
        if trackPullRequests {
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, stop in
                if let url = value as? URL, PullRequestChatLink(url) != nil {
                    hasPullRequest = true
                    stop.pointee = true
                }
            }
        }
        setPullRequestLinkTracking(hasPullRequest)
    }

    func configure(row: TranscriptSelectionRow?, block: Int, line: Int = 0, cell: Int = 0, offset: Int = 0) {
        owner = row?.owner
        start = .init(row: row?.index ?? 0, block: block, line: line, cell: cell, offset: offset)
        owner?.register(self)
    }

    var findHighlight: NSRange?

    func showDragHighlight(_ range: NSRange?) {
        let new = range.flatMap { $0.length > 0 ? $0 : nil }
        guard new != dragHighlight else { return }
        if let previous = dragHighlight {
            let valid = NSIntersectionRange(previous, NSRange(location: 0, length: string.utf16.count))
            layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: valid)
            if let findHighlight, NSMaxRange(findHighlight) <= string.utf16.count {
                layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.findHighlightColor, forCharacterRange: findHighlight)
            }
        }
        if let new {
            layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.selectedTextBackgroundColor, forCharacterRange: new)
        }
        dragHighlight = new
    }

    func position(at point: NSPoint) -> TranscriptTextPosition {
        var result = start
        result.offset += point.y < bounds.minY ? 0 : point.y >= bounds.maxY ? string.utf16.count
            : min(string.utf16.count, characterIndexForInsertion(at: point))
        return result
    }

    func link(at point: NSPoint) -> URL? {
        guard let index = characterIndex(onGlyphAt: point) else { return nil }
        return textStorage?.attribute(.link, at: index, effectiveRange: nil) as? URL
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let link = pullRequestActions == nil ? nil : pullRequestLink(at: event)?.link
        if dragHighlight != nil, let surface = owner?.surface {
            let menu = NSMenu()
            let copy = menu.addItem(withTitle: String(localized: "Copy"), action: #selector(TranscriptSelectionSurface.View.copy(_:)), keyEquivalent: "")
            copy.target = surface
            return link.map { addPullRequestMenu(to: menu, for: $0) } ?? menu
        }
        if let link { return addPullRequestMenu(to: NSMenu(), for: link) }
        return super.menu(for: event)
    }

    override func mouseDown(with event: NSEvent) {
        dismissPullRequestPreview()
        if let owner, owner.surface?.window != nil, event.clickCount == 1, !event.modifierFlags.contains(.control) {
            owner.begin(event, in: self)
        } else {
            owner?.clear()
            super.mouseDown(with: event)
        }
    }
}

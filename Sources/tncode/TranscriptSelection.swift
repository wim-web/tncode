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

/// One part of the selection document inside a text view that holds several: where the part starts in the document
/// and where its text lies in the view's text. What lies between two segments, such as the end of a paragraph or the
/// tab after a list marker, belongs to no part.
struct TranscriptRunSegment: Equatable {
    let start: TranscriptTextPosition
    let range: NSRange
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
        guard message.widget == nil, message.isProgress != true || found || expandedProgress.contains(message.id),
              !message.text.isEmpty else { return nil }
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
    /// A pressed pointer or a selection: the text under it stays where it is while a reply grows.
    var holdsSelection: Bool { press != nil || hasSelection }
    var holdsScrollPosition: Bool { holdsSelection || surface?.scrollController.followsTail == false }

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
            // The transcript rests where the drag leaves it.
            surface.scrollController.userScrolled()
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
        view.showDragHighlight(view.selectionRanges(for: range))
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
/// As the view behind the whole transcript it also gives the transcript's `TranscriptViewport` its scroll view and
/// the moment in each layout pass at which the scroll position is set.
struct TranscriptSelectionSurface: NSViewRepresentable {
    let owner: TranscriptSelectionController
    /// The viewport of a transcript whose rows are `TranscriptRow`s. Without one the surface keeps its own, which
    /// follows the end of the document and the reader's scrolls.
    var viewport: TranscriptViewport? = nil
    let thread: UUID
    let bottomInset: CGFloat
    let pasteboard: NSPasteboard
    let document: TranscriptSelectionDocument
    var foundSelection: ThreadFindSession.Selection? = nil
    var tracksDocumentEnd = true

    func followingComposerSubmissions(_ submissions: PassthroughSubject<UUID, Never>) -> some SwiftUI.View {
        onReceive(submissions) { id in
            guard let surface = owner.surface, surface.thread == id else { return }
            surface.followAfterSubmission()
        }
    }

    final class View: NSView, NSUserInterfaceValidations {
        weak var owner: TranscriptSelectionController?
        var thread: UUID?
        fileprivate(set) var viewport = TranscriptViewport()
        /// Set when this surface is hosted inside `TranscriptScrollView`; otherwise `viewport` owns scrolling.
        weak var externalScrollController: (any TranscriptScrollControlling)?
        var scrollController: any TranscriptScrollControlling { externalScrollController ?? viewport }
        var bottomInset: CGFloat = 0
        var pasteboard: NSPasteboard = .general
        var document: TranscriptSelectionDocument?
        var foundSelection: ThreadFindSession.Selection?
        var pullRequestActions: PullRequestLinkActions?
        var openLink: ((URL) -> Void)? { pullRequestActions?.openWorkspace }
        /// The thread's folder, which a relative file link is read against.
        var directory: String?
        var openFile: (@MainActor (ChatFileLink.Target) -> Bool)?
        override var acceptsFirstResponder: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            if externalScrollController == nil, superview != nil { viewport.attach(self) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if externalScrollController == nil { viewport.attach(self) }
        }

        /// AppKit lays this view out after SwiftUI has given the transcript and its document their sizes and before
        /// the window draws, so the scroll position set here is the one the new layout is first drawn with.
        override func layout() {
            super.layout()
            if externalScrollController == nil { viewport.reconcile() }
        }

        override func viewDidEndLiveResize() {
            super.viewDidEndLiveResize()
            if externalScrollController == nil { viewport.liveResizeEnded() }
        }

        func followAfterSubmission() {
            owner?.clear()
            scrollController.followTail()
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
        View()
    }

    func updateNSView(_ view: View, context: Context) {
        if view.thread != thread { owner.clear() }
        view.thread = thread
        view.owner = owner
        if let viewport, view.viewport !== viewport {
            view.viewport.detach(view)
            view.viewport = viewport
        }
        view.viewport.open(thread)
        view.viewport.bottomInset = bottomInset
        view.viewport.followsTailWhenAnchored = tracksDocumentEnd
        view.viewport.holdsPosition = { [weak owner] in owner?.holdsSelection ?? false }
        // A found message comes into view above the composer and stays there until the reader scrolls or closes Find.
        let foundChanged = foundSelection != view.foundSelection || document.foundMessageID != view.document?.foundMessageID
        if let found = document.foundMessageID, foundChanged {
            view.viewport.reveal(found)
        } else if document.foundMessageID == nil, view.document?.foundMessageID != nil {
            view.viewport.clearReveal()
        }
        view.bottomInset = bottomInset
        view.pasteboard = pasteboard
        owner.update(from: view.document, to: document)
        view.document = document
        view.foundSelection = foundSelection
        view.pullRequestActions = PullRequestLinkActions(environment: context.environment, pasteboard: pasteboard)
        view.directory = context.environment.chatVisualizationDirectory
        view.openFile = context.environment.openWorkspaceFile
        owner.surface = view
        view.viewport.attach(view)
    }

    static func dismantleNSView(_ view: View, coordinator: ()) {
        view.viewport.detach(view)
        if let owner = view.owner, owner.surface === view {
            owner.clear()
            owner.surface = nil
        }
    }
}

class TranscriptRunView: PullRequestLinkTextView {
    weak var owner: TranscriptSelectionController?
    var start = TranscriptTextPosition(row: 0)
    /// The parts of the selection document the text holds, in reading order, when it holds more than the one at
    /// `start`. With none, the whole text is that part.
    var segments: [TranscriptRunSegment]?
    override var pullRequestActions: PullRequestLinkActions? { owner?.surface?.pullRequestActions }
    private var dragHighlight: [NSRange] = []
    /// Whether the scroll gesture in progress goes to the scroll view out from this run's own.
    private var forwardsScrollGesture: Bool?
    /// The current text's sizes by proposed width. SwiftUI proposes the same width many times over while it lays
    /// a transcript out, and each measurement lays out the whole text.
    private var measuredSizes: [CGFloat: CGSize] = [:]
    private var textRevision: UInt64 = 0

    /// Shared scratch TextKit stack on the main actor so measuring text at a new width never allocates an
    /// `NSLayoutManager` or `NSTextStorage` per view or per resize frame.
    private static let measurer: (storage: NSTextStorage, layout: NSLayoutManager, container: NSTextContainer) = {
        let container = NSTextContainer(containerSize: CGSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        let storage = NSTextStorage()
        storage.addLayoutManager(layout)
        return (storage, layout, container)
    }()
    private static var nextTextRevision: UInt64 = 1
    private static weak var lastMeasuredView: TranscriptRunView?
    private static var lastMeasuredRevision: UInt64 = 0

    func measuredSize(for proposal: ProposedViewSize) -> CGSize {
        let width = min(proposal.width ?? .greatestFiniteMagnitude, .greatestFiniteMagnitude)
        if let size = measuredSizes[width] { return size }
        // The view's own container tracks its installed frame, which can differ from the proposed width.
        let measurer = Self.measurer
        if textRevision == 0 || Self.lastMeasuredView !== self || Self.lastMeasuredRevision != textRevision {
            measurer.storage.setAttributedString(attributedString())
            Self.lastMeasuredView = self
            Self.lastMeasuredRevision = textRevision
        }
        measurer.container.containerSize = CGSize(width: max(1, width), height: .greatestFiniteMagnitude)
        measurer.layout.ensureLayout(for: measurer.container)
        let size = measurer.layout.usedRect(for: measurer.container).size
        let measured = CGSize(width: min(width, ceil(size.width)), height: ceil(size.height))
        // A live resize proposes a new width at every step.
        if measuredSizes.count >= 4 { measuredSizes.removeAll(keepingCapacity: true) }
        measuredSizes[width] = measured
        return measured
    }

    /// Inline code's boxes lie under the text, and the selection over both.
    override func draw(_ dirtyRect: NSRect) {
        TranscriptInlineCode.draw(in: self, dirtyRect: dirtyRect)
        super.draw(dirtyRect)
    }

    /// A table (and an unwrapped code block) sits in a horizontal lane as tall as itself, so the lane's scroll
    /// view cannot scroll up or down. It still takes a vertical wheel over the table and lets it go nowhere, so
    /// the conversation cannot be scrolled while the pointer is on the table. A vertical wheel in that lane goes
    /// to the next scroll view out instead; a horizontal wheel, and a vertical one with Shift held (a mouse
    /// wheel's sideways scroll), stays with the lane. The movement that starts a gesture decides it, through
    /// its momentum, as a diagonal gesture does not reverse halfway.
    override func scrollWheel(with event: NSEvent) {
        let discrete = event.phase.isEmpty && event.momentumPhase.isEmpty
        if discrete || event.phase == .mayBegin || event.phase == .began {
            forwardsScrollGesture = nil
        }
        let forward = forwardsScrollGesture ?? forwardsToOuterScrollView(with: event)
        if event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
            forwardsScrollGesture = forward
        }
        if forward, let scroll = outerScrollView() {
            scroll.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    private func forwardsToOuterScrollView(with event: NSEvent) -> Bool {
        guard let enclosing = enclosingScrollView, outerScrollView() != nil,
              !Self.scrollsVertically(enclosing) else { return false }
        return event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            && abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
    }

    /// The scroll view one out from the one this run sits in: the transcript around a table's lane.
    private func outerScrollView() -> NSScrollView? {
        var skippedEnclosing = false
        var view = superview
        while let current = view {
            if let scroll = current as? NSScrollView {
                if skippedEnclosing { return scroll }
                skippedEnclosing = true
            }
            view = current.superview
        }
        return nil
    }

    private static func scrollsVertically(_ scroll: NSScrollView) -> Bool {
        guard let document = scroll.documentView else { return false }
        return document.frame.height > scroll.contentView.bounds.height + 1
    }

    /// Replaces the text. Every change to it comes through here or `textChanged`, so no size measured for the old
    /// text is reused.
    func setText(_ text: NSAttributedString, trackPullRequests: Bool = true) {
        textStorage?.setAttributedString(text)
        textChanged(trackPullRequests: trackPullRequests)
    }

    /// Call after editing the text storage in place.
    func textChanged(trackPullRequests: Bool = true) {
        textRevision = Self.nextTextRevision
        Self.nextTextRevision &+= 1
        measuredSizes.removeAll(keepingCapacity: true)
        // The layout manager dropped the highlight with the text it lay on. Registering with the selection's owner
        // after the change draws it over the new text.
        if !dragHighlight.isEmpty {
            let full = NSRange(location: 0, length: string.utf16.count)
            for range in dragHighlight {
                layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSIntersectionRange(range, full))
            }
            dragHighlight = []
        }
        var hasPullRequest = false
        if trackPullRequests, let text = textStorage {
            text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, stop in
                if let url = value as? URL, PullRequestChatLink(url) != nil {
                    hasPullRequest = true
                    stop.pointee = true
                }
            }
        }
        setPullRequestLinkTracking(hasPullRequest)
    }

    /// Sets a new text view up to show text and edit nothing, flush with its edges.
    func prepareToShowText() {
        isEditable = false
        isSelectable = true
        drawsBackground = false
        allowsUndo = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        usesFindBar = false
        usesFindPanel = false
        usesRuler = false
        importsGraphics = false
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        linkTextAttributes = [:]
    }

    func resetForReuse() {
        owner = nil
        start = TranscriptTextPosition(row: 0)
        segments = nil
        findHighlight = nil
        forwardsScrollGesture = nil
        showDragHighlight([])
        setSelectedRange(NSRange(location: 0, length: 0))
        dismissPullRequestPreview()
        setPullRequestLinkTracking(false)
        if textStorage?.length ?? 0 > 0 {
            setText(NSAttributedString(), trackPullRequests: false)
        } else {
            measuredSizes.removeAll(keepingCapacity: true)
        }
    }

    func configure(row: TranscriptSelectionRow?, block: Int, line: Int = 0, cell: Int = 0, offset: Int = 0) {
        owner = row?.owner
        start = .init(row: row?.index ?? 0, block: block, line: line, cell: cell, offset: offset)
        owner?.register(self)
    }

    var findHighlight: NSRange?

    /// The ranges of the text that `selection` covers. Where it runs from the end of one segment into the start of
    /// the next, what lies between the two is in the range, so a selection across paragraphs shows as one.
    func selectionRanges(for selection: TranscriptDragRange?) -> [NSRange] {
        guard let selection else { return [] }
        guard let segments else {
            return selection.within(start, length: string.utf16.count).flatMap { $0.length > 0 ? [$0] : nil } ?? []
        }
        var ranges: [NSRange] = []
        var reachedEnd = false
        for segment in segments {
            guard let part = selection.within(segment.start, length: segment.range.length) else {
                reachedEnd = false
                continue
            }
            let range = NSRange(location: segment.range.location + part.location, length: part.length)
            if reachedEnd, part.location == 0, let last = ranges.indices.last {
                ranges[last] = NSUnionRange(ranges[last], range)
            } else if range.length > 0 {
                ranges.append(range)
            } else {
                reachedEnd = false
                continue
            }
            reachedEnd = NSMaxRange(part) == segment.range.length
        }
        return ranges
    }

    func showDragHighlight(_ ranges: [NSRange]) {
        guard ranges != dragHighlight else { return }
        let full = NSRange(location: 0, length: string.utf16.count)
        for previous in dragHighlight {
            layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSIntersectionRange(previous, full))
        }
        if !dragHighlight.isEmpty, let findHighlight, NSMaxRange(findHighlight) <= full.length {
            layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.findHighlightColor, forCharacterRange: findHighlight)
        }
        for range in ranges {
            layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.selectedTextBackgroundColor,
                                                 forCharacterRange: NSIntersectionRange(range, full))
        }
        dragHighlight = ranges
    }

    func position(at point: NSPoint) -> TranscriptTextPosition {
        let length = string.utf16.count
        let index = point.y < bounds.minY ? 0 : point.y >= bounds.maxY ? length
            : min(length, characterIndexForInsertion(at: point))
        guard let segments, let first = segments.first else {
            var result = start
            result.offset += index
            return result
        }
        // An index between two segments belongs to the end of the one before it.
        let segment = segments.last { $0.range.location <= index } ?? first
        var result = segment.start
        result.offset += min(segment.range.length, max(0, index - segment.range.location))
        return result
    }

    func link(at point: NSPoint) -> URL? {
        guard let index = characterIndex(onGlyphAt: point) else { return nil }
        return textStorage?.attribute(.link, at: index, effectiveRange: nil) as? URL
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let link = pullRequestActions == nil ? nil : pullRequestLink(at: event)?.link
        if !dragHighlight.isEmpty, let surface = owner?.surface {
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

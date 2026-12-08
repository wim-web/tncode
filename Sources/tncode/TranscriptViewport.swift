import AppKit
import Observation
import SwiftUI

/// Common scroll-control surface shared between the native virtualized `TranscriptScrollView` and standalone
/// `TranscriptSelectionSurface` views in tests.
@MainActor
protocol TranscriptScrollControlling: AnyObject {
    var followsTail: Bool { get }
    func userScrolled()
    func followTail()
    @discardableResult func revealRange(in view: TranscriptRunView, range: NSRange) -> Bool
}

/// Measured row heights remembered across thread switches and draft round-trips so reopening a thread starts
/// with exact heights on the first layout pass.
@MainActor
final class TranscriptHeightCache {
    struct Entry {
        let width: CGFloat
        var heights: [String: CGFloat]
    }

    private var entries: [UUID: Entry] = [:]
    private var order: [UUID] = []
    private let capacity: Int

    init(capacity: Int = 24) {
        self.capacity = capacity
    }

    func entry(for thread: UUID) -> Entry? {
        entries[thread]
    }

    func save(_ heights: [String: CGFloat], width: CGFloat, for thread: UUID) {
        guard width > 0, !heights.isEmpty else { return }
        if var existing = entries[thread], abs(existing.width - width) <= 0.5 {
            for (id, height) in heights { existing.heights[id] = height }
            entries[thread] = existing
        } else {
            entries[thread] = Entry(width: width, heights: heights)
        }
        order.removeAll { $0 == thread }
        order.append(thread)
        while order.count > capacity {
            let evicted = order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }
}

/// Which rows of a transcript are built, how tall each one is, and where its scroll view rests.
///
/// A transcript is laid out by `TranscriptStack`, a plain vertical stack, not a lazy one. A lazy stack guesses the
/// height of every row it has not built, so the rows move as it builds them, and nothing holds the view on what the
/// reader is looking at while they move or while the window changes its width. Here every row has a height from the
/// start: the one it was last laid out with (remembered across thread switches), or an estimate until it has been
/// laid out once. A row far from the viewport stays in the stack as empty space of that height (`TranscriptRow`).
/// When a height turns out different, or the viewport changes, the scroll position is corrected in the same layout
/// pass, before anything is drawn: the end of the transcript stays at the bottom while the reader follows it, and
/// the row at the top of the viewport stays where it is otherwise.
@MainActor
final class TranscriptViewport: TranscriptScrollControlling {
    /// One message's row in the stack.
    @MainActor @Observable
    final class Row {
        let id: String
        /// False while the row stands in the stack as empty space `placeholderHeight` tall.
        fileprivate(set) var isBuilt: Bool
        fileprivate(set) var placeholderHeight: CGFloat
        /// Where the stack last put the row and how tall it was, an estimate until then. The stack writes them while
        /// it lays out, so they are not observed.
        @ObservationIgnored fileprivate var top: CGFloat = 0
        @ObservationIgnored fileprivate var height: CGFloat
        /// `isBuilt`, for the loops that run on every scroll step.
        @ObservationIgnored fileprivate var built: Bool
        /// True once `height` came from laying out the built row rather than an estimate.
        @ObservationIgnored fileprivate var measured: Bool

        fileprivate init(id: String, height: CGFloat, built: Bool, measured: Bool = false) {
            self.id = id
            self.height = height
            self.built = built
            self.measured = measured
            isBuilt = built
            placeholderHeight = height
        }

        fileprivate func setBuilt(_ value: Bool) {
            guard built != value else { return }
            built = value
            if !value, placeholderHeight != height { placeholderHeight = height }
            isBuilt = value
        }
    }

    /// What stays in place when the transcript or its viewport changes.
    enum Anchor: Equatable {
        /// The end of the transcript stays at the bottom of the viewport.
        case tail
        /// The row stays `offset` points above the top of the viewport. `height` and `width` are the row's and the
        /// stack's when the reader left it there, to keep the same lines at the top when a new width reflows the row.
        case row(id: String, offset: CGFloat, height: CGFloat, width: CGFloat)
        /// The row (or a highlighted match inside it) stays centered in the viewport above the composer.
        case centered(id: String, matchOffset: CGFloat? = nil, matchHeight: CGFloat? = nil)
        /// The scroll view stays where the reader left it, with no row to hold on to.
        case free
    }

    private struct CachedHeights {
        let width: CGFloat
        var heights: [String: CGFloat]
    }

    private(set) var anchor = Anchor.tail
    /// Off while something else places the transcript, such as a find match or an open preview.
    var followsTailWhenAnchored = true
    /// Asked on each pass: a pressed pointer or a selection keeps the text under it from moving away.
    var holdsPosition: () -> Bool = { false }
    /// The room the composer covers at the bottom of the viewport.
    var bottomInset: CGFloat = 0

    private var thread: UUID?
    private var rows: [Row] = []
    private var index: [String: Row] = [:]
    /// Measured row heights remembered per thread so switching back starts with exact heights.
    private var heightCache: [UUID: CachedHeights] = [:]
    private var heightCacheOrder: [UUID] = []
    private static let maxCachedThreads = 24
    /// False from a change to the rows until the stack has placed them.
    private var placed = false
    private var stackWidth: CGFloat = 0
    private var viewportHeight: CGFloat = 800
    /// A live resize that changes the width lays every built row out again at each step, so only the rows in view
    /// stay built until it ends.
    private var narrowed = false
    private var applying = false
    private var inLiveScroll = false
    private var pendingAnchorSync = true
    private var explicitScroll = true
    private var lastViewportHeight: CGFloat = 0
    private var lastDocumentHeight: CGFloat = 0
    private var lastStackTop: CGFloat = 0

    private weak var surface: NSView?
    private weak var scroll: NSScrollView?
    private var observers: [NSObjectProtocol] = []

    var followsTail: Bool { anchor == .tail }
    /// The last width laid out by the stack, or a default for estimating heights in resizable side panels.
    var estimatedWidth: CGFloat { stackWidth > 0 ? stackWidth : 480 }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    private var overscanMargin: CGFloat {
        narrowed ? 0 : max(viewportHeight * 0.75, 420)
    }

    // MARK: Height estimation

    /// Fast O(bytes) height estimate for an unbuilt message row so placeholders start close to final heights
    /// without parsing Markdown or touching TextKit.
    static func estimatedHeight(of message: ChatMessage, width: CGFloat, typography: T3Typography = T3Typography(),
                                isPanel: Bool = false) -> CGFloat {
        if message.isProgress == true || TranscriptCompactionRow.replacesMessage(message) { return 44 }
        let scale = max(0.5, typography.scale)
        let effectiveWidth = max(160, width)
        let bodyLine = 22.75 * scale
        let attachments = message.attachments ?? []
        if message.role == .user {
            let hasImages = !isPanel && attachments.contains { $0.hasImage == true }
            let fileCount = attachments.reduce(0) { $0 + (isPanel || $1.hasImage != true ? 1 : 0) }
            let imagesHeight: CGFloat = hasImages ? 200 : 0
            let filesHeight = CGFloat(fileCount) * 24
            let bubbleWidth = max(100, (isPanel ? effectiveWidth - 48 : effectiveWidth * 0.8) - 24)
            let emsPerLine = max(8, bubbleWidth / (14 * scale))
            let lines = estimatedWrappedLines(in: message.text, emsPerLine: emsPerLine, asciiEm: 0.54)
            var textHeight = message.text.isEmpty ? 0 : CGFloat(lines) * bodyLine
            if !isPanel && textHeight >= 352 { textHeight = 176 + 24 }
            let chrome: CGFloat = (message.text.isEmpty && fileCount == 0 ? 0 : 24) + (isPanel ? 16 : 44)
            return max(44, (imagesHeight + filesHeight + textHeight + chrome).rounded(.up))
        }
        let bodyEms = max(10, (effectiveWidth - 8) / (14 * scale))
        let codeLine = CGFloat(typography.codeSize) * 1.375
        let codeEms = max(10, (effectiveWidth - 30) / (CGFloat(typography.codeSize) * 0.62))
        var height: CGFloat = isPanel ? 20 : 44
        var inFence = false
        var previousBlank = true
        let utf8 = message.text.utf8
        var lineStart = utf8.startIndex
        while lineStart <= utf8.endIndex {
            var lineEnd = lineStart
            while lineEnd < utf8.endIndex && utf8[lineEnd] != 0x0A {
                lineEnd = utf8.index(after: lineEnd)
            }
            let slice = utf8[lineStart..<lineEnd]
            var trimmedStart = slice.startIndex
            while trimmedStart < slice.endIndex && (slice[trimmedStart] == 0x20 || slice[trimmedStart] == 0x09) {
                trimmedStart = slice.index(after: trimmedStart)
            }
            let trimmed = slice[trimmedStart..<slice.endIndex]
            if trimmed.isEmpty {
                if !previousBlank {
                    height += inFence ? codeLine : 10.4
                    previousBlank = true
                }
            } else {
                previousBlank = false
                let first = trimmed[trimmed.startIndex]
                if isFencePrefix(trimmed) {
                    if !inFence { height += 50 }
                    inFence.toggle()
                } else if inFence {
                    let lines = estimatedWrappedLineCount(slice, emsPerLine: codeEms, asciiEm: 0.62)
                    height += CGFloat(lines) * codeLine
                } else if first == 0x23 { // '#'
                    let lines = estimatedWrappedLineCount(trimmed, emsPerLine: max(8, bodyEms * 0.8), asciiEm: 0.56)
                    height += 28 + CGFloat(lines) * 24 * scale
                } else if first == 0x7C { // '|'
                    height += 34 * scale
                } else {
                    let lines = estimatedWrappedLineCount(trimmed, emsPerLine: bodyEms, asciiEm: 0.54)
                    height += CGFloat(lines) * bodyLine
                }
            }
            if lineEnd == utf8.endIndex { break }
            lineStart = utf8.index(after: lineEnd)
        }
        return max(44, height.rounded(.up))
    }

    private static func isFencePrefix(_ utf8: Substring.UTF8View.SubSequence) -> Bool {
        guard let first = utf8.first, first == 0x60 || first == 0x7E else { return false } // '`' or '~'
        var count = 0
        for byte in utf8 {
            if byte == first {
                count += 1
                if count == 3 { return true }
            } else {
                return false
            }
        }
        return false
    }

    private static func estimatedWrappedLines(in text: String, emsPerLine: CGFloat, asciiEm: CGFloat) -> Int {
        let utf8 = text.utf8
        guard !utf8.isEmpty else { return 0 }
        var total = 0
        var lineStart = utf8.startIndex
        while lineStart <= utf8.endIndex {
            var lineEnd = lineStart
            while lineEnd < utf8.endIndex && utf8[lineEnd] != 0x0A {
                lineEnd = utf8.index(after: lineEnd)
            }
            total += estimatedWrappedLineCount(utf8[lineStart..<lineEnd], emsPerLine: emsPerLine, asciiEm: asciiEm)
            if lineEnd == utf8.endIndex { break }
            lineStart = utf8.index(after: lineEnd)
        }
        return max(1, total)
    }

    private static func estimatedWrappedLineCount(_ utf8: Substring.UTF8View.SubSequence, emsPerLine: CGFloat,
                                                  asciiEm: CGFloat) -> Int {
        var ems: CGFloat = 0
        for byte in utf8 {
            if byte < 0x80 {
                ems += asciiEm
            } else if byte >= 0xC0 {
                // Lead byte of a multi-byte UTF-8 sequence (CJK, emoji, etc.) is approximately 1 em wide.
                ems += 1.0
            }
        }
        return max(1, Int(ceil(ems / emsPerLine)))
    }

    // MARK: Rows

    /// The rows for the messages with `ids`, in order. The transcript's view asks while it is built, so a row made
    /// here starts built or not and nothing a view already reads is changed.
    func rows(in thread: UUID, ids: [String], width: CGFloat = 0, estimatedHeight: (Int) -> CGFloat) -> [Row] {
        if self.thread != thread { open(thread) }
        if rows.count == ids.count, zip(rows, ids).allSatisfy({ $0.id == $1 }) { return rows }
        let cached = heightCache[thread]
        let targetWidth = width > 0 ? width : stackWidth
        var next: [Row] = []
        next.reserveCapacity(ids.count)
        var created: [Int] = []
        for (position, id) in ids.enumerated() {
            if let row = index[id] {
                next.append(row)
            } else {
                let height: CGFloat
                let measured: Bool
                if let cached, let saved = cached.heights[id] {
                    if targetWidth > 0, cached.width > 0, abs(cached.width - targetWidth) > 2 {
                        height = max(28, (saved * (cached.width / targetWidth)).rounded(.up))
                        measured = false
                    } else {
                        height = max(1, saved)
                        measured = true
                    }
                } else {
                    height = max(1, estimatedHeight(position))
                    measured = false
                }
                next.append(Row(id: id, height: height, built: false, measured: measured))
                created.append(position)
            }
        }
        if created.count == next.count || (!next.isEmpty && !next.contains(where: \.built)) {
            // A transcript that just opened (or had all built rows removed): build enough rows for the full
            // viewport plus overscan so the first layout pass draws the entire visible screen with no gap.
            if case .centered(let id, _, _) = anchor, let target = next.firstIndex(where: { $0.id == id }) {
                buildAround(index: target, in: next)
            } else {
                buildTail(in: next)
            }
        } else {
            // A row that joins built rows is built with them, as a reply is when it follows the reader's last message.
            for position in created {
                let before = position > 0 ? next[position - 1].built : false
                let after = position + 1 < next.count ? next[position + 1].built : false
                if before || after || (followsTail && position == next.count - 1) { next[position].setBuilt(true) }
            }
        }
        rows = next
        index = Dictionary(next.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        placed = false
        pendingAnchorSync = true
        return next
    }

    private func buildTail(in list: [Row]) {
        var filled: CGFloat = 0
        let wanted = viewportHeight + overscanMargin + bottomInset
        for row in list.reversed() {
            row.setBuilt(true)
            filled += row.height
            if filled >= wanted { break }
        }
    }

    private func buildAround(index target: Int, in list: [Row]) {
        guard list.indices.contains(target) else { return }
        list[target].setBuilt(true)
        let eachSide = viewportHeight * 0.75 + overscanMargin
        var above: CGFloat = 0
        var i = target - 1
        while i >= 0 && above < eachSide {
            list[i].setBuilt(true)
            above += list[i].height
            i -= 1
        }
        var below: CGFloat = 0
        var j = target + 1
        while j < list.count && below < eachSide {
            list[j].setBuilt(true)
            below += list[j].height
            j += 1
        }
    }

    private func saveCachedHeights() {
        guard let thread, stackWidth > 0, !rows.isEmpty else { return }
        var heights: [String: CGFloat] = heightCache[thread]?.width == stackWidth
            ? (heightCache[thread]?.heights ?? [:]) : [:]
        var any = false
        for row in rows where row.measured {
            heights[row.id] = row.height
            any = true
        }
        guard any else { return }
        heightCache[thread] = CachedHeights(width: stackWidth, heights: heights)
        heightCacheOrder.removeAll { $0 == thread }
        heightCacheOrder.append(thread)
        while heightCacheOrder.count > Self.maxCachedThreads {
            let evicted = heightCacheOrder.removeFirst()
            heightCache.removeValue(forKey: evicted)
        }
    }

    /// Another thread's transcript starts at its end.
    func open(_ thread: UUID?) {
        guard self.thread != thread else { return }
        saveCachedHeights()
        self.thread = thread
        rows = []
        index = [:]
        placed = false
        anchor = .tail
        pendingAnchorSync = true
        explicitScroll = true
    }

    // MARK: Layout

    /// The stack placed its rows: `tops` and `heights` hold where, for the rows in `placedRows`.
    fileprivate func stackPlaced(rows placedRows: [Row], tops: [CGFloat], heights: [CGFloat], width: CGFloat) {
        for (position, row) in placedRows.enumerated() {
            row.top = tops[position]
            row.height = heights[position]
            if row.built { row.measured = true }
        }
        if width != stackWidth {
            if stackWidth > 0, surface?.inLiveResize == true { narrowed = true }
            stackWidth = width
        }
        placed = true
        pendingAnchorSync = true
        // The scroll position is set once this pass has given the document its size.
        surface?.needsLayout = true
    }

    /// Holds the anchor and builds the rows around the viewport. The surface calls it from its `layout()`, which
    /// AppKit runs after SwiftUI has laid the transcript out and before it draws.
    func reconcile() {
        observeScrollView()
        guard let geometry = geometry() else { return }
        viewportHeight = geometry.viewport
        let geometryChanged = abs(geometry.viewport - lastViewportHeight) > 0.25
            || abs(geometry.document - lastDocumentHeight) > 0.25
            || abs(geometry.stackTop - lastStackTop) > 0.25
        if pendingAnchorSync || geometryChanged {
            applyAnchor(geometry)
            pendingAnchorSync = false
            explicitScroll = false
        }
        if let updated = self.geometry() {
            lastViewportHeight = updated.viewport
            lastDocumentHeight = updated.document
            lastStackTop = updated.stackTop
            updateWindow(updated)
        }
    }

    private struct Geometry {
        /// From the top of the document to the top of the viewport.
        let offset: CGFloat
        let viewport: CGFloat
        let document: CGFloat
        /// From the top of the document to the top of the stack.
        let stackTop: CGFloat

        var maximumOffset: CGFloat { max(0, document - viewport) }
    }

    private func geometry() -> Geometry? {
        guard let scroll = scroll ?? surface?.enclosingScrollView, let document = scroll.documentView else { return nil }
        let visible = scroll.documentVisibleRect
        guard visible.height > 0 else { return nil }
        let offset = document.isFlipped ? visible.minY - document.bounds.minY : document.bounds.maxY - visible.maxY
        var stackTop: CGFloat = 0
        if let surface, surface.isDescendant(of: document) {
            let frame = surface.convert(surface.bounds, to: document)
            stackTop = document.isFlipped ? frame.minY - document.bounds.minY : document.bounds.maxY - frame.maxY
        }
        return Geometry(offset: offset, viewport: visible.height, document: document.bounds.height, stackTop: stackTop)
    }

    private func setOffset(_ offset: CGFloat) {
        guard let scroll = scroll ?? surface?.enclosingScrollView, let document = scroll.documentView else { return }
        let clip = scroll.contentView
        let visible = scroll.documentVisibleRect
        let docY = document.isFlipped ? document.bounds.minY + offset
            : document.bounds.maxY - offset - visible.height
        let docRect = NSRect(x: visible.minX, y: docY, width: visible.width, height: visible.height)
        let targetBounds = document.convert(docRect, to: clip)
        let origin = clip.constrainBoundsRect(targetBounds).origin
        guard abs(origin.y - clip.bounds.origin.y) > 0.25 else { return }
        applying = true
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
        applying = false
    }

    private func applyAnchor(_ geometry: Geometry) {
        switch anchor {
        case .tail:
            guard followsTailWhenAnchored, !holdsPosition() else { return }
            // Preserve active elastic overscroll past the bottom during a live trackpad pull.
            if inLiveScroll, !explicitScroll, geometry.offset > geometry.maximumOffset + 0.5 { return }
            setOffset(geometry.maximumOffset)
        case .row(let id, let offset, let height, let width):
            guard placed, let row = index[id] else { return }
            var inner = offset
            if width > 0, stackWidth > 0, abs(width - stackWidth) > 0.25, height > 0, offset > 0 {
                // The same share of the row stays above the viewport's top when a new width reflows its text.
                inner = offset <= height ? offset * row.height / height : row.height + offset - height
                anchor = .row(id: id, offset: inner, height: row.height, width: stackWidth)
            } else if abs(row.height - height) > 0.25 {
                anchor = .row(id: id, offset: inner, height: row.height, width: stackWidth)
            }
            if inLiveScroll, !explicitScroll,
               geometry.offset < -0.5 || geometry.offset > geometry.maximumOffset + 0.5 { return }
            setOffset(geometry.stackTop + row.top + inner)
        case .centered(let id, let matchOffset, let matchHeight):
            guard placed, let row = index[id] else { return }
            let room = max(0, geometry.viewport - bottomInset)
            if let matchOffset, let matchHeight {
                let target = matchHeight <= room
                    ? geometry.stackTop + row.top + matchOffset + matchHeight / 2 - room / 2
                    : geometry.stackTop + row.top + matchOffset - 16
                setOffset(target)
            } else if row.height <= room {
                setOffset(geometry.stackTop + row.top + row.height / 2 - room / 2)
            } else {
                setOffset(geometry.stackTop + row.top - 16)
            }
        case .free:
            break
        }
    }

    /// Builds the rows within overscan of the viewport and lets go of the ones far beyond that.
    private func updateWindow(_ geometry: Geometry) {
        guard placed, !rows.isEmpty else { return }
        let top = geometry.offset - geometry.stackTop
        let bottom = top + geometry.viewport
        let margin = overscanMargin
        let keep = narrowed ? 180 : margin * 2 + 240
        for row in rows {
            let end = row.top + row.height
            if end > top - margin && row.top < bottom + margin {
                row.setBuilt(true)
            } else if row.built, end < top - keep || row.top > bottom + keep {
                row.setBuilt(false)
            }
        }
    }

    // MARK: Scrolling

    /// The reader moved the transcript: it now rests where they left it, or follows its end when they left it there.
    func userScrolled() {
        guard let geometry = geometry() else { return }
        userScrolled(geometry: geometry)
    }

    private func userScrolled(geometry: Geometry) {
        let distance = geometry.maximumOffset - geometry.offset
        if distance <= (followsTail ? 2 : 1) {
            anchor = .tail
            return
        }
        let top = geometry.offset - geometry.stackTop
        if placed, let row = rows.first(where: { $0.top + $0.height > top }) ?? rows.last {
            anchor = .row(id: row.id, offset: top - row.top, height: row.height, width: stackWidth)
        } else {
            anchor = .free
        }
    }

    /// Follows the end of the transcript again, as a sent message does.
    func followTail() {
        anchor = .tail
        explicitScroll = true
        pendingAnchorSync = true
        buildTail(in: rows)
        surface?.needsLayout = true
    }

    /// Brings the row with `id` into view above the composer and keeps it there until the reader scrolls.
    func reveal(_ id: String) {
        anchor = .centered(id: id, matchOffset: nil, matchHeight: nil)
        explicitScroll = true
        pendingAnchorSync = true
        if let target = rows.firstIndex(where: { $0.id == id }) {
            buildAround(index: target, in: rows)
        }
        surface?.needsLayout = true
    }

    /// Releases a find reveal when Find closes without moving the current scroll position.
    func clearReveal() {
        guard case .centered = anchor else { return }
        if let geometry = geometry() {
            userScrolled(geometry: geometry)
        } else {
            anchor = .free
        }
    }

    /// Centers a highlighted character range inside a `TranscriptRunView` above the composer.
    /// Returns true when the viewport handled the reveal, false when the view is not inside a scroll view yet.
    @discardableResult
    func revealRange(in view: TranscriptRunView, range: NSRange) -> Bool {
        guard let scroll = scroll ?? surface?.enclosingScrollView, let document = scroll.documentView,
              let layout = view.layoutManager, let container = view.textContainer,
              let geometry = geometry() else { return false }
        let length = view.string.utf16.count
        guard length > 0 else { return false }
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: length))
        let glyphs = layout.glyphRange(forCharacterRange: clamped, actualCharacterRange: nil)
        let localRect = layout.boundingRect(forGlyphRange: glyphs, in: container)
            .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
        let docRect = view.convert(localRect, to: document)
        let docTop = document.isFlipped ? docRect.minY - document.bounds.minY : document.bounds.maxY - docRect.maxY
        let matchHeight = max(1, docRect.height)
        if case .centered(let id, _, _) = anchor, let row = index[id] {
            anchor = .centered(id: id, matchOffset: docTop - (geometry.stackTop + row.top), matchHeight: matchHeight)
        }
        let room = max(0, geometry.viewport - bottomInset)
        let target = matchHeight <= room ? docTop + matchHeight / 2 - room / 2 : docTop - 16
        setOffset(target)
        return true
    }

    // MARK: The scroll view

    /// `surface` is the transcript's background view: it lies over the whole stack inside the scroll view's document.
    func attach(_ surface: NSView) {
        if self.surface !== surface {
            self.surface = surface
            stopObserving()
        }
        observeScrollView()
        pendingAnchorSync = true
        surface.needsLayout = true
    }

    func detach(_ surface: NSView) {
        guard self.surface === surface else { return }
        saveCachedHeights()
        self.surface = nil
        stopObserving()
        // The transcript view left the hierarchy (e.g. switched to a draft); reopening the same thread later
        // starts fresh at its tail with cached row heights.
        thread = nil
        rows = []
        index = [:]
        placed = false
        anchor = .tail
        pendingAnchorSync = true
        explicitScroll = true
    }

    func liveResizeEnded() {
        guard narrowed else { return }
        narrowed = false
        pendingAnchorSync = true
        surface?.needsLayout = true
    }

    private func stopObserving() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        scroll = nil
        inLiveScroll = false
    }

    private func observeScrollView() {
        guard let found = surface?.enclosingScrollView, let document = found.documentView else { return }
        guard found !== scroll else { return }
        stopObserving()
        scroll = found
        let clip = found.contentView
        let center = NotificationCenter.default
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        document.postsFrameChangedNotifications = true
        // A new size for the document or the viewport is followed in the layout pass that brought it.
        for view in [clip, document] {
            observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingAnchorSync = true
                    self.surface?.needsLayout = true
                }
            })
        }
        observers.append(center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: found, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.inLiveScroll = true }
        })
        observers.append(center.addObserver(forName: NSScrollView.didLiveScrollNotification, object: found, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.userScrolled() }
        })
        observers.append(center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: found, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.inLiveScroll = false
                self.userScrolled()
            }
        })
        observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.applying, let geometry = self.geometry() else { return }
                // Scrollbar drags, track clicks and keyboard scrolling change clip bounds without posting
                // didLiveScrollNotification. Distinguish them from resize/document-growth clamping by verifying
                // viewport and document sizes did not change.
                let geometryStable = self.placed
                    && abs(geometry.viewport - self.lastViewportHeight) < 0.5
                    && abs(geometry.document - self.lastDocumentHeight) < 0.5
                    && abs(geometry.stackTop - self.lastStackTop) < 0.5
                    && self.surface?.inLiveResize != true
                if self.inLiveScroll || geometryStable {
                    self.userScrolled(geometry: geometry)
                }
                self.updateWindow(geometry)
            }
        })
    }
}

private struct TranscriptRowLayoutKey: LayoutValueKey {
    static let defaultValue: TranscriptViewport.Row? = nil
}

/// A message's row in a `TranscriptStack`: its content while it is near the viewport, and empty space of the height
/// the content last had while it is not.
struct TranscriptRow<Content: View>: View {
    let row: TranscriptViewport.Row
    @ViewBuilder let content: () -> Content

    var body: some View {
        Group {
            if row.isBuilt {
                content()
            } else {
                Color.clear.frame(height: row.placeholderHeight)
            }
        }
        .layoutValue(key: TranscriptRowLayoutKey.self, value: row)
    }
}

/// The transcript's rows from top to bottom, each as wide as the stack and as tall as it asks to be. It tells the
/// viewport where it put every `TranscriptRow`.
struct TranscriptStack: Layout {
    let viewport: TranscriptViewport

    struct Cache {
        var width: CGFloat?
        var heights: [CGFloat] = []
    }

    static var layoutProperties: LayoutProperties {
        var properties = LayoutProperties()
        properties.stackOrientation = .vertical
        return properties
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) { cache = Cache() }

    private func measure(width: CGFloat, subviews: Subviews, cache: inout Cache) {
        let proposal = ProposedViewSize(width: width, height: nil)
        cache.heights = subviews.map { $0.sizeThatFits(proposal).height }
        cache.width = width
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        // The transcript is given its width. Without one it keeps the width it last had.
        guard let width = proposal.width ?? cache.width, width.isFinite, width >= 1 else { return .zero }
        // SwiftUI asks again only when a row or the width changed, so the rows are asked again too.
        measure(width: width, subviews: subviews, cache: &cache)
        return CGSize(width: width, height: cache.heights.reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        if cache.width != bounds.width || cache.heights.count != subviews.count {
            measure(width: bounds.width, subviews: subviews, cache: &cache)
        }
        var rows: [TranscriptViewport.Row] = []
        var tops: [CGFloat] = []
        var heights: [CGFloat] = []
        var y: CGFloat = 0
        for (position, subview) in subviews.enumerated() {
            let height = cache.heights[position]
            subview.place(at: CGPoint(x: bounds.minX, y: bounds.minY + y), anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: height))
            if let row = subview[TranscriptRowLayoutKey.self] {
                if rows.last === row {
                    // A row whose content is several views takes the room of them all.
                    heights[heights.count - 1] += height
                } else {
                    rows.append(row)
                    tops.append(y)
                    heights.append(height)
                }
            }
            y += height
        }
        // SwiftUI lays a window's views out on the main thread.
        guard Thread.isMainThread else { return }
        let width = bounds.width
        MainActor.assumeIsolated { viewport.stackPlaced(rows: rows, tops: tops, heights: heights, width: width) }
    }
}

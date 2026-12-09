import AppKit
import Combine
import SwiftUI

/// Snapshot of SwiftUI environment values forwarded into each hosted transcript cell so row views see the same
/// palette, typography, workspace actions and link handlers as the enclosing `WorkspaceView` or panel.
struct TranscriptHostedEnvironment {
    struct Key: Equatable {
        let colorScheme: ColorScheme
        let themes: T3ThemeChoice
        let typography: T3Typography
        let visualizationDirectory: String?
        let widgetDirectory: URL?
    }

    let key: Key
    let runChatCommand: (@MainActor (String) -> Void)?
    let openWorkspaceFile: (@MainActor (ChatFileLink.Target) -> Bool)?
    let openURL: OpenURLAction
    let pullRequestPanelActions: PullRequestPanelActions
    let pullRequestWorkspace: WorkspaceModel?
    let openWorkspaceContentLink: @MainActor (URL) -> Void
    let toasts: ToastCenter?
    let keybindings: KeybindingConfig

    @MainActor
    init(_ environment: EnvironmentValues) {
        key = Key(
            colorScheme: environment.colorScheme,
            themes: environment.t3Themes,
            typography: environment.t3Typography,
            visualizationDirectory: environment.chatVisualizationDirectory,
            widgetDirectory: environment.chatWidgetDirectory
        )
        runChatCommand = environment.runChatCommand
        openWorkspaceFile = environment.openWorkspaceFile
        openURL = environment.openURL
        pullRequestPanelActions = environment.pullRequestPanelActions
        pullRequestWorkspace = environment.pullRequestWorkspace
        openWorkspaceContentLink = environment.openWorkspaceContentLink
        toasts = environment.toasts
        keybindings = environment.keybindings
    }
}

private struct HostedCellView<Content: View>: View {
    let identity: String
    let content: Content?
    let environment: TranscriptHostedEnvironment

    var body: some View {
        Group {
            if let content {
                content
                    .id(identity)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Color.clear.frame(height: 0)
            }
        }
        .environment(\.colorScheme, environment.key.colorScheme)
        .environment(\.t3Themes, environment.key.themes)
        .t3Typography(environment.key.typography)
        .environment(\.chatVisualizationDirectory, environment.key.visualizationDirectory)
        .environment(\.chatWidgetDirectory, environment.key.widgetDirectory)
        .environment(\.runChatCommand, environment.runChatCommand)
        .environment(\.openWorkspaceFile, environment.openWorkspaceFile)
        .environment(\.openURL, environment.openURL)
        .environment(\.pullRequestPanelActions, environment.pullRequestPanelActions)
        .environment(\.pullRequestWorkspace, environment.pullRequestWorkspace)
        .environment(\.openWorkspaceContentLink, environment.openWorkspaceContentLink)
        .environment(\.toasts, environment.toasts)
        .environment(\.keybindings, environment.keybindings)
    }
}

private final class TranscriptHostingCell<Content: View>: NSHostingController<HostedCellView<Content>> {
    var onIntrinsicSizeInvalidated: (() -> Void)?
    /// Set whenever the scroll engine assigns `view.frame`; the resulting `viewDidLayout` pass is our own layout
    /// rather than an internal SwiftUI content size change, so we skip a redundant `sizeThatFits(in:)`.
    var awaitingFrameLayout = false

    override func viewDidLayout() {
        super.viewDidLayout()
        if awaitingFrameLayout {
            awaitingFrameLayout = false
            return
        }
        onIntrinsicSizeInvalidated?()
    }

    func setFrame(_ rect: NSRect) {
        if view.frame != rect {
            awaitingFrameLayout = true
            view.frame = rect
        }
    }

    func measureHeight(width: CGFloat) -> CGFloat {
        let safeWidth = max(1, width)
        let size = sizeThatFits(in: CGSize(width: safeWidth, height: CGFloat.greatestFiniteMagnitude))
        return max(0, ceil(size.height))
    }
}

private final class TranscriptDocumentView: NSView {
    override var isFlipped: Bool { true }
    var onLayout: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }
}

private final class TranscriptNativeScrollView: NSScrollView {
    var onLayout: (() -> Void)?
    var onEndLiveResize: (() -> Void)?

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onEndLiveResize?()
    }
}

/// Native AppKit virtualized transcript scroll view.
///
/// Only the message rows intersecting the visible viewport plus a compact overscan buffer are mounted as hosted
/// views (typically 5–8 rows regardless of thread length); every other message exists only as a lightweight
/// `(id, top, height)` slot backed by measured heights or a fast O(bytes) height estimate. Scroll anchoring runs
/// synchronously inside AppKit's layout pass before drawing so:
/// - switching threads always lands immediately on the end of the conversation (never blank, even long -> short),
/// - scrolling smoothly compensates height changes above the viewport without jumping,
/// - resizing the window preserves the exact visible message and line without jumping, and
/// - typing, streaming and sidebar updates never diff or lay out offscreen rows.
struct TranscriptScrollView<HeaderKey: Equatable, RowKey: Equatable, FooterKey: Equatable,
                            Header: View, RowContent: View, Footer: View>: NSViewRepresentable {
    let threadID: UUID
    let messages: [ChatMessage]
    let messagesRevision: UInt64
    let headerKey: HeaderKey
    let rowKey: RowKey
    let footerKey: FooterKey
    /// Fixed column width (main transcript), or nil to fill `viewportWidth - laneLeading - horizontalPadding` (panels).
    let laneWidth: CGFloat?
    let laneLeading: CGFloat
    let horizontalPadding: CGFloat
    let bottomInset: CGFloat
    let selection: TranscriptSelectionController
    let pasteboard: NSPasteboard
    let stream: TranscriptStream
    let expandedProgress: Set<String>
    let foundSelection: ThreadFindSession.Selection?
    let tracksDocumentEnd: Bool
    let submissions: PassthroughSubject<UUID, Never>
    let heightCache: TranscriptHeightCache
    let accessibilityID: String
    let isPanel: Bool
    @ViewBuilder let header: () -> Header
    @ViewBuilder let rowContent: (Int, ChatMessage) -> RowContent
    @ViewBuilder let footer: () -> Footer

    func makeCoordinator() -> Coordinator {
        Coordinator(heightCache: heightCache, isPanel: isPanel)
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.makeScrollView(accessibilityID: accessibilityID)
    }

    // The viewport takes its parent’s proposed size regardless of which message views are mounted.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update(from: self, environment: context.environment)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator: TranscriptScrollControlling {
        private struct RowSlot {
            let id: String
            var top: CGFloat
            var height: CGFloat
            var measured: Bool
        }

        private enum Anchor: Equatable {
            case tail
            case row(id: String, offset: CGFloat, height: CGFloat, width: CGFloat)
            case centered(id: String, matchOffset: CGFloat? = nil, matchHeight: CGFloat? = nil)
            case free
        }

        private let heightCache: TranscriptHeightCache
        private let isPanel: Bool

        private var scrollView: TranscriptNativeScrollView?
        private var documentView: TranscriptDocumentView?
        private let selectionSurface = TranscriptSelectionSurface.View()

        private struct DetachedCacheKey: Hashable {
            let threadID: UUID
            let messageID: String
        }

        private struct DetachedCellEntry {
            let cell: TranscriptHostingCell<RowContent>
            let message: ChatMessage
            let index: Int
            let endsTurn: Bool
            let rowKey: RowKey
            let envKey: TranscriptHostedEnvironment.Key
            let measuredWidth: CGFloat
            let measuredHeight: CGFloat
        }

        private var headerCell: TranscriptHostingCell<Header>?
        private var footerCell: TranscriptHostingCell<Footer>?
        private var mountedCells: [Int: TranscriptHostingCell<RowContent>] = [:]
        /// Recently detached live cells kept off-superview so scrolling back or switching back to a recent thread
        /// reuses already-rendered SwiftUI/TextKit views without keeping offscreen hosting views in `documentView`.
        private var detachedCache: [DetachedCacheKey: DetachedCellEntry] = [:]
        private var detachedCacheOrder: [DetachedCacheKey] = []
        private static var maxDetachedCacheSize: Int { 24 }
        private var cellPool: [TranscriptHostingCell<RowContent>] = []
        private static var maxCellPoolSize: Int { 16 }

        private var threadID: UUID?
        private var messages: [ChatMessage] = []
        private var messagesRevision: UInt64 = .max
        private var headerKey: HeaderKey?
        private var rowKey: RowKey?
        private var footerKey: FooterKey?
        private var envKey: TranscriptHostedEnvironment.Key?
        private var hostedEnvironment: TranscriptHostedEnvironment?
        private var rowBuilder: ((Int, ChatMessage) -> RowContent)?

        private var slots: [RowSlot] = []
        private var indexByID: [String: Int] = [:]
        private var headerHeight: CGFloat = 0
        private var messagesHeight: CGFloat = 0
        private var footerHeight: CGFloat = 0
        private var totalHeight: CGFloat { headerHeight + messagesHeight + footerHeight }

        private var requestedLaneWidth: CGFloat?
        private var requestedLaneLeading: CGFloat = 0
        private var requestedHorizontalPadding: CGFloat = 0
        private var bottomInset: CGFloat = 0
        private var tracksDocumentEnd = true
        private var expandedProgress: Set<String> = []
        private var foundSelection: ThreadFindSession.Selection?

        private var currentLaneWidth: CGFloat = 0
        private var currentLaneLeading: CGFloat = 0
        private var currentViewportSize: CGSize = .zero
        private var lastDocumentHeight: CGFloat = 0

        private var headerDirty = true
        private var footerDirty = true
        private var dirtyMountedRows: Set<Int> = []
        private var needsReconcile = true
        private var explicitScroll = true
        private var isUpdatingLayout = false
        private var applyingScroll = false
        private var inLiveScroll = false
        private var narrowedForLiveResize = false

        private var anchor: Anchor = .tail

        private weak var selectionOwner: TranscriptSelectionController?
        private weak var observedStream: TranscriptStream?
        private var streamObserverID: UUID?
        private var submissionCancellable: AnyCancellable?
        private var observers: [NSObjectProtocol] = []

        var followsTail: Bool { anchor == .tail }

        init(heightCache: TranscriptHeightCache, isPanel: Bool) {
            self.heightCache = heightCache
            self.isPanel = isPanel
        }

        deinit {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
        }

        // MARK: Setup & Teardown

        func makeScrollView(accessibilityID: String) -> NSScrollView {
            let scroll = TranscriptNativeScrollView()
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            scroll.hasVerticalScroller = true
            scroll.hasHorizontalScroller = false
            scroll.autohidesScrollers = true
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentView.drawsBackground = false
            scroll.setAccessibilityIdentifier(accessibilityID)

            let document = TranscriptDocumentView(frame: .zero)
            document.wantsLayer = true
            document.translatesAutoresizingMaskIntoConstraints = true
            document.autoresizingMask = []

            selectionSurface.externalScrollController = self
            selectionSurface.translatesAutoresizingMaskIntoConstraints = true
            selectionSurface.autoresizingMask = []
            document.addSubview(selectionSurface)

            scroll.documentView = document
            self.scrollView = scroll
            self.documentView = document

            scroll.onLayout = { [weak self] in
                self?.viewportDidLayout()
            }
            scroll.onEndLiveResize = { [weak self] in
                self?.liveResizeEnded()
            }
            document.onLayout = { [weak self] in
                self?.documentDidLayout()
            }

            installObservers(scroll: scroll)
            return scroll
        }

        func teardown() {
            saveCachedHeights()
            if let stream = observedStream, let id = streamObserverID {
                stream.removePartialObserver(id)
            }
            observedStream = nil
            streamObserverID = nil
            submissionCancellable?.cancel()
            submissionCancellable = nil
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
            if let owner = selectionOwner, owner.surface === selectionSurface {
                owner.clear()
                owner.surface = nil
            }
            selectionSurface.externalScrollController = nil
            for cell in mountedCells.values {
                cell.view.removeFromSuperview()
            }
            mountedCells.removeAll()
            for entry in detachedCache.values {
                entry.cell.view.removeFromSuperview()
            }
            detachedCache.removeAll()
            detachedCacheOrder.removeAll()
            for cell in cellPool {
                cell.view.removeFromSuperview()
            }
            cellPool.removeAll()
            headerCell?.view.removeFromSuperview()
            headerCell = nil
            footerCell?.view.removeFromSuperview()
            footerCell = nil
        }

        private func installObservers(scroll: NSScrollView) {
            let clip = scroll.contentView
            let center = NotificationCenter.default
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.viewportDidLayout() }
            })
            observers.append(center.addObserver(forName: NSScrollView.willStartLiveScrollNotification, object: scroll, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.inLiveScroll = true }
            })
            observers.append(center.addObserver(forName: NSScrollView.didLiveScrollNotification, object: scroll, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.userScrolled()
                    if self.needsReconcile || self.visibilityWindowNeedsUpdate() {
                        self.reconcile()
                    }
                }
            })
            observers.append(center.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scroll, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.inLiveScroll = false
                    self.userScrolled()
                    if self.needsReconcile || self.visibilityWindowNeedsUpdate() {
                        self.reconcile()
                    }
                }
            })
            observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.clipBoundsDidChange() }
            })
        }

        // MARK: SwiftUI Update Entry Point

        func update(from view: TranscriptScrollView, environment: EnvironmentValues) {
            let env = TranscriptHostedEnvironment(environment)
            let envChanged = envKey != env.key
            hostedEnvironment = env
            envKey = env.key
            rowBuilder = view.rowContent

            let threadChanged = threadID != view.threadID
            let messagesChanged = threadChanged || messagesRevision != view.messagesRevision || messages.count != view.messages.count
            let headerChanged = threadChanged || headerKey != view.headerKey || envChanged
            let rowChanged = threadChanged || rowKey != view.rowKey || envChanged
            let footerChanged = threadChanged || footerKey != view.footerKey || envChanged
            let geometryParamChanged = requestedLaneWidth != view.laneWidth
                || abs(requestedLaneLeading - view.laneLeading) > 0.25
                || abs(requestedHorizontalPadding - view.horizontalPadding) > 0.25
                || abs(bottomInset - view.bottomInset) > 0.25

            requestedLaneWidth = view.laneWidth
            requestedLaneLeading = view.laneLeading
            requestedHorizontalPadding = view.horizontalPadding
            bottomInset = view.bottomInset
            tracksDocumentEnd = view.tracksDocumentEnd
            expandedProgress = view.expandedProgress

            // Wire selection surface & submissions & stream observer.
            if threadChanged { view.selection.clear() }
            selectionOwner = view.selection
            selectionSurface.thread = view.threadID
            selectionSurface.owner = view.selection
            selectionSurface.bottomInset = view.bottomInset
            selectionSurface.pasteboard = view.pasteboard
            selectionSurface.pullRequestActions = PullRequestLinkActions(environment: environment, pasteboard: view.pasteboard)
            selectionSurface.directory = env.key.visualizationDirectory
            selectionSurface.openFile = env.openWorkspaceFile
            view.selection.surface = selectionSurface

            if observedStream !== view.stream {
                if let old = observedStream, let id = streamObserverID { old.removePartialObserver(id) }
                observedStream = view.stream
                streamObserverID = view.stream.addPartialObserver { [weak self] partial in
                    self?.streamPartialDidChange(partial)
                }
            }
            if submissionCancellable == nil {
                submissionCancellable = view.submissions.sink { [weak self] id in
                    guard let self, self.threadID == id else { return }
                    self.selectionSurface.followAfterSubmission()
                }
            }

            if threadChanged {
                openThread(view.threadID, messages: view.messages, typography: env.key.typography)
            } else if messagesChanged {
                updateMessages(view.messages, typography: env.key.typography)
            }
            messagesRevision = view.messagesRevision

            let foundChanged = foundSelection != view.foundSelection
            let previousFound = foundSelection
            foundSelection = view.foundSelection

            // Keep selection document in sync whenever thread/messages/progress/find changed.
            if threadChanged || messagesChanged || rowChanged || foundChanged {
                updateSelectionDocument(partial: view.stream.partial)
            }

            if let found = view.foundSelection, foundChanged {
                reveal(found.messageID)
            } else if view.foundSelection == nil, previousFound != nil {
                clearReveal()
            }

            // Ensure header and footer cells exist and update only when their keys changed.
            ensureHeaderAndFooter(view: view, env: env, headerChanged: headerChanged, footerChanged: footerChanged)
            headerKey = view.headerKey
            rowKey = view.rowKey
            footerKey = view.footerKey

            // Refresh ONLY mounted rows when rowKey or environment changed (never touches offscreen rows).
            if rowChanged && !threadChanged {
                refreshAllMountedRows(env: env)
            }

            if threadChanged || messagesChanged || headerChanged || rowChanged || footerChanged || foundChanged || geometryParamChanged {
                needsReconcile = true
                if scrollView?.contentView.bounds.height ?? 0 > 0 {
                    reconcile()
                } else {
                    documentView?.needsLayout = true
                }
            }
        }

        private func updateSelectionDocument(partial: String) {
            let next = TranscriptSelectionDocument(
                messages: messages,
                partial: partial,
                expandedProgress: expandedProgress,
                foundMessageID: foundSelection?.messageID
            )
            selectionOwner?.update(from: selectionSurface.document, to: next)
            selectionSurface.document = next
        }

        private func streamPartialDidChange(_ partial: String) {
            updateSelectionDocument(partial: partial)
            footerDirty = true
            needsReconcile = true
            documentView?.needsLayout = true
        }

        private func ensureHeaderAndFooter(view: TranscriptScrollView, env: TranscriptHostedEnvironment,
                                           headerChanged: Bool, footerChanged: Bool) {
            guard let documentView else { return }
            let threadIdentity = view.threadID.uuidString
            if headerCell == nil {
                let cell = TranscriptHostingCell(rootView: HostedCellView(
                    identity: "header-\(threadIdentity)", content: view.header(), environment: env
                ))
                cell.sizingOptions = []
                cell.view.translatesAutoresizingMaskIntoConstraints = true
                cell.view.autoresizingMask = []
                cell.onIntrinsicSizeInvalidated = { [weak self] in
                    guard let self, !self.isUpdatingLayout, !self.headerDirty, let headerCell = self.headerCell else { return }
                    let next = headerCell.measureHeight(width: max(1, self.currentLaneWidth))
                    guard abs(next - self.headerHeight) > 0.25 else { return }
                    self.headerDirty = true
                    self.needsReconcile = true
                    self.documentView?.needsLayout = true
                }
                documentView.addSubview(cell.view)
                headerCell = cell
                headerDirty = true
            } else if headerChanged {
                isUpdatingLayout = true
                headerCell?.rootView = HostedCellView(
                    identity: "header-\(threadIdentity)", content: view.header(), environment: env
                )
                isUpdatingLayout = false
                headerDirty = true
            }

            if footerCell == nil {
                let cell = TranscriptHostingCell(rootView: HostedCellView(
                    identity: "footer-\(threadIdentity)", content: view.footer(), environment: env
                ))
                cell.sizingOptions = []
                cell.view.translatesAutoresizingMaskIntoConstraints = true
                cell.view.autoresizingMask = []
                cell.onIntrinsicSizeInvalidated = { [weak self] in
                    guard let self, !self.isUpdatingLayout, !self.footerDirty, let footerCell = self.footerCell else { return }
                    let next = footerCell.measureHeight(width: max(1, self.currentLaneWidth))
                    guard abs(next - self.footerHeight) > 0.25 else { return }
                    self.footerDirty = true
                    self.needsReconcile = true
                    self.documentView?.needsLayout = true
                }
                documentView.addSubview(cell.view)
                footerCell = cell
                footerDirty = true
            } else if footerChanged {
                isUpdatingLayout = true
                footerCell?.rootView = HostedCellView(
                    identity: "footer-\(threadIdentity)", content: view.footer(), environment: env
                )
                isUpdatingLayout = false
                footerDirty = true
            }
        }

        // MARK: Thread & Message State Transitions

        private func saveCachedHeights() {
            guard let threadID, currentLaneWidth > 0, !slots.isEmpty else { return }
            var measured: [String: CGFloat] = [:]
            for slot in slots where slot.measured {
                measured[slot.id] = slot.height
            }
            heightCache.save(measured, width: currentLaneWidth, for: threadID)
        }

        private func openThread(_ id: UUID, messages nextMessages: [ChatMessage], typography: T3Typography) {
            saveCachedHeights()
            detachAllMountedCells()
            threadID = id
            messages = nextMessages
            anchor = .tail
            explicitScroll = true
            dirtyMountedRows.removeAll()
            rebuildSlots(for: id, messages: nextMessages, typography: typography)
        }

        private func rebuildSlots(for id: UUID, messages nextMessages: [ChatMessage], typography: T3Typography) {
            let cached = heightCache.entry(for: id)
            let estimateWidth = effectiveLaneWidthForEstimate()
            slots = []
            slots.reserveCapacity(nextMessages.count)
            indexByID = Dictionary(minimumCapacity: nextMessages.count)
            var y: CGFloat = 0
            for (i, message) in nextMessages.enumerated() {
                let height: CGFloat
                let measured: Bool
                if let cached, let saved = cached.heights[message.id] {
                    if estimateWidth > 0, cached.width > 0, abs(cached.width - estimateWidth) > 2 {
                        height = max(28, (saved * (cached.width / estimateWidth)).rounded(.up))
                        measured = false
                    } else {
                        height = max(1, saved)
                        measured = true
                    }
                } else {
                    height = max(1, TranscriptViewport.estimatedHeight(
                        of: message, width: estimateWidth, typography: typography, isPanel: isPanel
                    ))
                    measured = false
                }
                slots.append(RowSlot(id: message.id, top: y, height: height, measured: measured))
                indexByID[message.id] = i
                y += height
            }
            messagesHeight = y
        }

        private func updateMessages(_ nextMessages: [ChatMessage], typography: T3Typography) {
            let previousMessages = messages
            let previousSlots = slots
            let previousIndexByID = indexByID
            let estimateWidth = effectiveLaneWidthForEstimate()

            // Map surviving cells by message ID so mounted rows keep their views and measured heights.
            var survivingCells: [String: TranscriptHostingCell<RowContent>] = [:]
            for (oldIndex, cell) in mountedCells {
                if previousSlots.indices.contains(oldIndex) {
                    survivingCells[previousSlots[oldIndex].id] = cell
                }
            }

            var nextSlots: [RowSlot] = []
            nextSlots.reserveCapacity(nextMessages.count)
            var nextIndexByID: [String: Int] = Dictionary(minimumCapacity: nextMessages.count)
            var nextMounted: [Int: TranscriptHostingCell<RowContent>] = [:]
            var nextDirty: Set<Int> = []
            var y: CGFloat = 0
            let env = hostedEnvironment
            let builder = rowBuilder

            for (newIndex, message) in nextMessages.enumerated() {
                nextIndexByID[message.id] = newIndex
                if let oldIndex = previousIndexByID[message.id] {
                    var slot = previousSlots[oldIndex]
                    let messageChanged = previousMessages[oldIndex] != message
                    let oldEndsTurn = oldIndex == previousMessages.count - 1
                        ? true : previousMessages[oldIndex + 1].role == .user
                    let newEndsTurn = newIndex == nextMessages.count - 1
                        ? true : nextMessages[newIndex + 1].role == .user
                    let rowNeedsUpdate = messageChanged || oldIndex != newIndex || oldEndsTurn != newEndsTurn
                    if messageChanged && survivingCells[message.id] == nil {
                        slot.height = max(1, TranscriptViewport.estimatedHeight(
                            of: message, width: estimateWidth, typography: typography, isPanel: isPanel
                        ))
                        slot.measured = false
                    }
                    slot.top = y
                    nextSlots.append(slot)
                    y += slot.height
                    if let cell = survivingCells.removeValue(forKey: message.id) {
                        nextMounted[newIndex] = cell
                        if rowNeedsUpdate, let env, let builder {
                            isUpdatingLayout = true
                            cell.rootView = HostedCellView(
                                identity: message.id, content: builder(newIndex, message), environment: env
                            )
                            isUpdatingLayout = false
                            nextDirty.insert(newIndex)
                        }
                    }
                } else {
                    let height = max(1, TranscriptViewport.estimatedHeight(
                        of: message, width: estimateWidth, typography: typography, isPanel: isPanel
                    ))
                    nextSlots.append(RowSlot(id: message.id, top: y, height: height, measured: false))
                    y += height
                }
            }

            // Recycle cells whose messages were removed.
            for cell in survivingCells.values {
                recycleCell(cell)
            }

            messages = nextMessages
            slots = nextSlots
            indexByID = nextIndexByID
            messagesHeight = y
            mountedCells = nextMounted
            dirtyMountedRows = nextDirty
            // Rebind cell dirty callbacks to their new indices.
            for (index, cell) in mountedCells {
                bindInvalidationHandler(cell, rowID: slots[index].id)
            }
        }

        private func refreshAllMountedRows(env: TranscriptHostedEnvironment) {
            guard let builder = rowBuilder else { return }
            isUpdatingLayout = true
            for (index, cell) in mountedCells where messages.indices.contains(index) {
                let message = messages[index]
                cell.rootView = HostedCellView(
                    identity: message.id, content: builder(index, message), environment: env
                )
                dirtyMountedRows.insert(index)
            }
            isUpdatingLayout = false
        }

        // MARK: Cell Pool & Detached Live Cache

        private func endsTurn(at index: Int, in list: [ChatMessage]) -> Bool {
            index == list.count - 1 ? true : list[index + 1].role == .user
        }

        private func acquireCell(for index: Int, message: ChatMessage, width: CGFloat,
                                 env: TranscriptHostedEnvironment,
                                 builder: (Int, ChatMessage) -> RowContent) -> (cell: TranscriptHostingCell<RowContent>, cachedHeight: CGFloat?) {
            let ends = endsTurn(at: index, in: messages)
            if let threadID, let rowKey {
                let key = DetachedCacheKey(threadID: threadID, messageID: message.id)
                if let cached = detachedCache.removeValue(forKey: key) {
                    detachedCacheOrder.removeAll { $0 == key }
                    let cell = cached.cell
                    if cached.message == message && cached.index == index && cached.endsTurn == ends
                        && cached.rowKey == rowKey && cached.envKey == env.key {
                        bindInvalidationHandler(cell, rowID: message.id)
                        let height = abs(cached.measuredWidth - width) <= 0.25 ? cached.measuredHeight : nil
                        if height != nil { cell.awaitingFrameLayout = true }
                        return (cell, height)
                    }
                    // Same cell shell, different inputs: reuse without allocating a new NSHostingController.
                    cell.rootView = HostedCellView(identity: message.id, content: builder(index, message), environment: env)
                    bindInvalidationHandler(cell, rowID: message.id)
                    return (cell, nil)
                }
            }
            let root = HostedCellView(identity: message.id, content: builder(index, message), environment: env)
            let cell: TranscriptHostingCell<RowContent>
            if let recycled = cellPool.popLast() {
                recycled.rootView = root
                cell = recycled
            } else {
                cell = TranscriptHostingCell(rootView: root)
                cell.sizingOptions = []
                cell.view.translatesAutoresizingMaskIntoConstraints = true
                cell.view.autoresizingMask = []
            }
            bindInvalidationHandler(cell, rowID: message.id)
            return (cell, nil)
        }

        private func bindInvalidationHandler(_ cell: TranscriptHostingCell<RowContent>, rowID: String) {
            cell.onIntrinsicSizeInvalidated = { [weak self, weak cell] in
                guard let self, !self.isUpdatingLayout, let cell,
                      let index = self.indexByID[rowID], self.slots.indices.contains(index),
                      !self.dirtyMountedRows.contains(index) else { return }
                let next = max(1, cell.measureHeight(width: max(1, self.currentLaneWidth)))
                guard abs(next - self.slots[index].height) > 0.25 else { return }
                self.dirtyMountedRows.insert(index)
                self.needsReconcile = true
                self.documentView?.needsLayout = true
            }
        }

        private func detachCell(_ cell: TranscriptHostingCell<RowContent>, at index: Int) {
            cell.onIntrinsicSizeInvalidated = nil
            cell.view.removeFromSuperview()
            guard let threadID, let rowKey, let envKey, currentLaneWidth > 0,
                  messages.indices.contains(index), slots.indices.contains(index), slots[index].measured else {
                recycleCell(cell)
                return
            }
            let message = messages[index]
            let key = DetachedCacheKey(threadID: threadID, messageID: message.id)
            if let replaced = detachedCache.removeValue(forKey: key) {
                detachedCacheOrder.removeAll { $0 == key }
                recycleCell(replaced.cell)
            }
            detachedCache[key] = DetachedCellEntry(
                cell: cell, message: message, index: index,
                endsTurn: endsTurn(at: index, in: messages),
                rowKey: rowKey, envKey: envKey,
                measuredWidth: currentLaneWidth, measuredHeight: slots[index].height
            )
            detachedCacheOrder.append(key)
            while detachedCacheOrder.count > Self.maxDetachedCacheSize {
                let evictedKey = detachedCacheOrder.removeFirst()
                if let evicted = detachedCache.removeValue(forKey: evictedKey) {
                    recycleCell(evicted.cell)
                }
            }
        }

        private func recycleCell(_ cell: TranscriptHostingCell<RowContent>) {
            cell.onIntrinsicSizeInvalidated = nil
            if let env = hostedEnvironment, cellPool.count < Self.maxCellPoolSize {
                let wasUpdating = isUpdatingLayout
                isUpdatingLayout = true
                cell.rootView = HostedCellView(identity: "", content: nil, environment: env)
                // Flush the empty root so SelectableTranscriptText.dismantleNSView returns NSTextViews to viewPool.
                cell.view.layoutSubtreeIfNeeded()
                cell.view.removeFromSuperview()
                isUpdatingLayout = wasUpdating
                cellPool.append(cell)
            } else {
                cell.view.removeFromSuperview()
            }
        }

        private func detachAllMountedCells() {
            for (index, cell) in mountedCells {
                detachCell(cell, at: index)
            }
            mountedCells.removeAll(keepingCapacity: true)
        }

        // MARK: Layout & Virtualization Engine

        private func effectiveLaneWidthForEstimate() -> CGFloat {
            if let requestedLaneWidth, requestedLaneWidth > 0 { return requestedLaneWidth }
            if currentLaneWidth > 0 { return currentLaneWidth }
            if let width = scrollView?.contentView.bounds.width, width > 0 {
                return max(1, width - requestedLaneLeading - requestedHorizontalPadding)
            }
            return isPanel ? 480 : 736
        }

        private func viewportDidLayout() {
            guard let scrollView else { return }
            let viewportSize = scrollView.contentView.bounds.size
            guard viewportSize.width >= 1, viewportSize.height >= 1 else { return }
            let nextLaneWidth = requestedLaneWidth ?? max(1, viewportSize.width - requestedLaneLeading - requestedHorizontalPadding)
            if currentLaneWidth > 0, abs(nextLaneWidth - currentLaneWidth) > 0.25, scrollView.inLiveResize {
                narrowedForLiveResize = true
            }
            if abs(viewportSize.width - currentViewportSize.width) > 0.25
                || abs(viewportSize.height - currentViewportSize.height) > 0.25
                || abs(nextLaneWidth - currentLaneWidth) > 0.25
                || needsReconcile {
                needsReconcile = true
                reconcile()
            }
        }

        private func documentDidLayout() {
            if needsReconcile { reconcile() }
        }

        private func liveResizeEnded() {
            guard narrowedForLiveResize else { return }
            narrowedForLiveResize = false
            needsReconcile = true
            reconcile()
        }

        private func visibilityWindowNeedsUpdate() -> Bool {
            guard let scrollView, !slots.isEmpty else { return false }
            let viewportHeight = scrollView.contentView.bounds.height
            guard viewportHeight >= 1 else { return false }
            let visibleTop = scrollView.contentView.bounds.origin.y - headerHeight
            let visibleBottom = visibleTop + viewportHeight
            let overscan: CGFloat = narrowedForLiveResize ? 60 : max(viewportHeight * 0.45, 280)
            let keep: CGFloat = narrowedForLiveResize ? 160 : overscan * 2 + 200
            for index in slotRange(minY: visibleTop - overscan, maxY: visibleBottom + overscan) {
                if mountedCells[index] == nil { return true }
            }
            for index in mountedCells.keys {
                guard slots.indices.contains(index) else { return true }
                let slot = slots[index]
                let end = slot.top + slot.height
                if end < visibleTop - keep || slot.top > visibleBottom + keep { return true }
            }
            return false
        }

        private func clipBoundsDidChange() {
            guard !applyingScroll, !isUpdatingLayout, let scrollView, let documentView else { return }
            let viewport = scrollView.contentView.bounds.size
            guard viewport.height > 0 else { return }
            let geometryStable = abs(viewport.height - currentViewportSize.height) < 0.5
                && abs(documentView.bounds.height - lastDocumentHeight) < 0.5
                && !scrollView.inLiveResize
            if inLiveScroll || geometryStable {
                userScrolled()
            }
            guard needsReconcile || headerDirty || footerDirty || !dirtyMountedRows.isEmpty || visibilityWindowNeedsUpdate() else {
                return
            }
            needsReconcile = true
            reconcile()
        }

        private func recomputeTops(from startIndex: Int = 0) {
            guard !slots.isEmpty else {
                messagesHeight = 0
                return
            }
            var y: CGFloat = startIndex == 0 ? 0 : slots[startIndex - 1].top + slots[startIndex - 1].height
            for i in startIndex..<slots.count {
                slots[i].top = y
                y += slots[i].height
            }
            messagesHeight = y
        }

        /// Binary-searches the half-open slot index range intersecting `[minY, maxY]` in messages coordinates.
        private func slotRange(minY: CGFloat, maxY: CGFloat) -> Range<Int> {
            guard !slots.isEmpty, maxY > minY else { return 0..<0 }
            var low = 0
            var high = slots.count
            while low < high {
                let mid = (low + high) >> 1
                if slots[mid].top + slots[mid].height <= minY {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            let start = low
            var end = start
            while end < slots.count && slots[end].top < maxY {
                end += 1
            }
            return start..<end
        }

        private func reconcile() {
            guard !isUpdatingLayout, let scrollView, let documentView else { return }
            let viewportSize = scrollView.contentView.bounds.size
            guard viewportSize.width >= 1, viewportSize.height >= 1 else { return }

            isUpdatingLayout = true
            defer { isUpdatingLayout = false }

            let effectiveLaneWidth = max(1, requestedLaneWidth ?? (viewportSize.width - requestedLaneLeading - requestedHorizontalPadding))
            let effectiveLaneLeading = requestedLaneLeading

            let widthChanged = abs(effectiveLaneWidth - currentLaneWidth) > 0.25
            let leadingChanged = abs(effectiveLaneLeading - currentLaneLeading) > 0.25
            let viewportWidthChanged = abs(viewportSize.width - currentViewportSize.width) > 0.25
            let viewportHeightChanged = abs(viewportSize.height - currentViewportSize.height) > 0.25

            currentLaneWidth = effectiveLaneWidth
            currentLaneLeading = effectiveLaneLeading
            currentViewportSize = viewportSize

            // Fast path: resizing a comfortable-width window where only horizontal centering (`laneLeading`) moved.
            if !widthChanged && !viewportHeightChanged && !headerDirty && !footerDirty && dirtyMountedRows.isEmpty && !explicitScroll {
                if leadingChanged || viewportWidthChanged {
                    updateDocumentFrame(viewportSize: viewportSize)
                    positionMountedFrames(leading: effectiveLaneLeading, width: effectiveLaneWidth)
                    lastDocumentHeight = totalHeight
                    needsReconcile = false
                    return
                }
            }

            // 1. Measure header and footer when dirty or width changed.
            if let headerCell, headerDirty || widthChanged {
                headerHeight = headerCell.measureHeight(width: effectiveLaneWidth)
                headerDirty = false
            }
            if let footerCell, footerDirty || widthChanged {
                footerHeight = footerCell.measureHeight(width: effectiveLaneWidth)
                footerDirty = false
            }

            // 2. Re-measure mounted rows whose content or width changed.
            let rowsToMeasure: [Int] = widthChanged
                ? mountedCells.keys.sorted()
                : dirtyMountedRows.sorted()
            var earliestChanged = slots.count
            for rowIndex in rowsToMeasure {
                guard let cell = mountedCells[rowIndex], slots.indices.contains(rowIndex) else { continue }
                let newHeight = max(1, cell.measureHeight(width: effectiveLaneWidth))
                if abs(slots[rowIndex].height - newHeight) > 0.25 || !slots[rowIndex].measured {
                    slots[rowIndex].height = newHeight
                    slots[rowIndex].measured = true
                    earliestChanged = min(earliestChanged, rowIndex)
                }
            }
            dirtyMountedRows.removeAll(keepingCapacity: true)
            if earliestChanged < slots.count {
                recomputeTops(from: earliestChanged)
            }

            updateDocumentFrame(viewportSize: viewportSize)
            applyAnchor(viewportHeight: viewportSize.height)

            // 3. Synchronize mounted window with the current scroll offset, compensating any height deltas
            //    above the anchored row in the same layout pass before drawing.
            let overscan: CGFloat = narrowedForLiveResize ? 60 : max(viewportSize.height * 0.45, 280)
            let keep: CGFloat = narrowedForLiveResize ? 160 : overscan * 2 + 200
            let protectedID: String? = switch anchor {
            case .row(let id, _, _, _): id
            case .centered(let id, _, _): id
            case .tail, .free: nil
            }

            if let env = hostedEnvironment, let builder = rowBuilder {
                for _ in 0..<3 {
                    let visibleTop = scrollView.contentView.bounds.origin.y - headerHeight
                    let visibleBottom = visibleTop + viewportSize.height

                    // Unmount rows far outside the keep window, preserving their exact measured heights.
                    let unmountKeys = mountedCells.keys.filter { index in
                        guard slots.indices.contains(index) else { return true }
                        let slot = slots[index]
                        if slot.id == protectedID { return false }
                        let end = slot.top + slot.height
                        return end < visibleTop - keep || slot.top > visibleBottom + keep
                    }
                    for index in unmountKeys {
                        if let cell = mountedCells.removeValue(forKey: index) {
                            detachCell(cell, at: index)
                        }
                    }

                    // Mount rows intersecting [visibleTop - overscan, visibleBottom + overscan].
                    var desired = Set(slotRange(minY: visibleTop - overscan, maxY: visibleBottom + overscan))
                    if let protectedID, let protectedIndex = indexByID[protectedID] {
                        desired.insert(protectedIndex)
                    }

                    var mountedAny = false
                    var firstDelta = slots.count
                    for index in desired.sorted() where mountedCells[index] == nil {
                        guard messages.indices.contains(index), slots.indices.contains(index) else { continue }
                        let message = messages[index]
                        let acquired = acquireCell(for: index, message: message, width: effectiveLaneWidth,
                                                   env: env, builder: builder)
                        let cell = acquired.cell
                        if cell.view.superview !== documentView {
                            documentView.addSubview(cell.view)
                        }
                        mountedCells[index] = cell
                        let newHeight = acquired.cachedHeight ?? max(1, cell.measureHeight(width: effectiveLaneWidth))
                        if abs(slots[index].height - newHeight) > 0.25 || !slots[index].measured {
                            slots[index].height = newHeight
                            slots[index].measured = true
                            firstDelta = min(firstDelta, index)
                        }
                        mountedAny = true
                    }

                    if firstDelta < slots.count {
                        recomputeTops(from: firstDelta)
                        updateDocumentFrame(viewportSize: viewportSize)
                        applyAnchor(viewportHeight: viewportSize.height)
                    }
                    if !mountedAny || firstDelta == slots.count { break }
                }
            }

            positionMountedFrames(leading: effectiveLaneLeading, width: effectiveLaneWidth)
            lastDocumentHeight = totalHeight
            explicitScroll = false
            needsReconcile = false
        }

        private func updateDocumentFrame(viewportSize: CGSize) {
            guard let documentView else { return }
            let docSize = CGSize(width: viewportSize.width, height: totalHeight)
            if abs(documentView.frame.size.width - docSize.width) > 0.25
                || abs(documentView.frame.size.height - docSize.height) > 0.25 {
                documentView.frame = NSRect(origin: .zero, size: docSize)
            }
            let surfaceRect = NSRect(x: 0, y: 0, width: viewportSize.width, height: max(viewportSize.height, totalHeight))
            if selectionSurface.frame != surfaceRect {
                selectionSurface.frame = surfaceRect
            }
        }

        private func positionMountedFrames(leading: CGFloat, width: CGFloat) {
            if let headerCell {
                headerCell.setFrame(NSRect(x: leading, y: 0, width: width, height: headerHeight))
            }
            for (index, cell) in mountedCells where slots.indices.contains(index) {
                let slot = slots[index]
                cell.setFrame(NSRect(x: leading, y: headerHeight + slot.top, width: width, height: slot.height))
            }
            if let footerCell {
                footerCell.setFrame(NSRect(x: leading, y: headerHeight + messagesHeight, width: width, height: footerHeight))
            }
        }

        // MARK: Scroll Anchoring & `TranscriptScrollControlling`

        private func setOffset(_ offset: CGFloat) {
            guard let scrollView else { return }
            let clip = scrollView.contentView
            var target = clip.bounds
            target.origin.y = offset
            let origin = clip.constrainBoundsRect(target).origin
            guard abs(origin.y - clip.bounds.origin.y) > 0.25 else { return }
            applyingScroll = true
            clip.scroll(to: origin)
            scrollView.reflectScrolledClipView(clip)
            applyingScroll = false
        }

        private func applyAnchor(viewportHeight: CGFloat) {
            guard let scrollView else { return }
            let currentOffset = scrollView.contentView.bounds.origin.y
            let maximumOffset = max(0, totalHeight - viewportHeight)
            switch anchor {
            case .tail:
                guard tracksDocumentEnd, selectionOwner?.holdsSelection != true else { return }
                if inLiveScroll, !explicitScroll, currentOffset > maximumOffset + 0.5 { return }
                setOffset(maximumOffset)
            case .row(let id, let offset, let height, let width):
                guard let rowIndex = indexByID[id] else { return }
                let slot = slots[rowIndex]
                var inner = offset
                if width > 0, currentLaneWidth > 0, abs(width - currentLaneWidth) > 0.25, height > 0, offset > 0 {
                    // Keep the same proportion of the anchored row above the top edge when width reflows its text.
                    inner = offset <= height ? offset * slot.height / height : slot.height + offset - height
                    anchor = .row(id: id, offset: inner, height: slot.height, width: currentLaneWidth)
                } else if abs(slot.height - height) > 0.25 {
                    anchor = .row(id: id, offset: inner, height: slot.height, width: currentLaneWidth)
                }
                if inLiveScroll, !explicitScroll,
                   currentOffset < -0.5 || currentOffset > maximumOffset + 0.5 { return }
                setOffset(headerHeight + slot.top + inner)
            case .centered(let id, let matchOffset, let matchHeight):
                guard let rowIndex = indexByID[id] else { return }
                let slot = slots[rowIndex]
                let room = max(0, viewportHeight - bottomInset)
                if let matchOffset, let matchHeight {
                    let target = matchHeight <= room
                        ? headerHeight + slot.top + matchOffset + matchHeight / 2 - room / 2
                        : headerHeight + slot.top + matchOffset - 16
                    setOffset(target)
                } else if slot.height <= room {
                    setOffset(headerHeight + slot.top + slot.height / 2 - room / 2)
                } else {
                    setOffset(headerHeight + slot.top - 16)
                }
            case .free:
                break
            }
        }

        func userScrolled() {
            guard let scrollView else { return }
            let viewportHeight = scrollView.contentView.bounds.height
            guard viewportHeight > 0 else { return }
            let offset = scrollView.contentView.bounds.origin.y
            let maximumOffset = max(0, totalHeight - viewportHeight)
            let distance = maximumOffset - offset
            if distance <= (followsTail ? 2 : 1) {
                anchor = .tail
                return
            }
            let messageOffset = offset - headerHeight
            if !slots.isEmpty {
                let range = slotRange(minY: messageOffset, maxY: messageOffset + viewportHeight)
                let slot = range.first.map { slots[$0] } ?? (messageOffset < 0 ? slots.first : slots.last)
                if let slot {
                    anchor = .row(id: slot.id, offset: messageOffset - slot.top, height: slot.height, width: currentLaneWidth)
                    return
                }
            }
            anchor = .free
        }

        func followTail() {
            anchor = .tail
            explicitScroll = true
            needsReconcile = true
            if scrollView?.contentView.bounds.height ?? 0 > 0 {
                reconcile()
            } else {
                documentView?.needsLayout = true
            }
        }

        func reveal(_ id: String) {
            anchor = .centered(id: id, matchOffset: nil, matchHeight: nil)
            explicitScroll = true
            needsReconcile = true
        }

        func clearReveal() {
            guard case .centered = anchor else { return }
            userScrolled()
        }

        @discardableResult
        func revealRange(in view: TranscriptRunView, range: NSRange) -> Bool {
            guard let scrollView, let documentView,
                  let layout = view.layoutManager, let container = view.textContainer else { return false }
            let viewportHeight = scrollView.contentView.bounds.height
            let length = view.string.utf16.count
            guard viewportHeight > 0, length > 0 else { return false }
            let clamped = NSIntersectionRange(range, NSRange(location: 0, length: length))
            let glyphs = layout.glyphRange(forCharacterRange: clamped, actualCharacterRange: nil)
            let localRect = layout.boundingRect(forGlyphRange: glyphs, in: container)
                .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
            let docRect = view.convert(localRect, to: documentView)
            let docTop = docRect.minY
            let matchHeight = max(1, docRect.height)
            if case .centered(let id, _, _) = anchor, let rowIndex = indexByID[id] {
                let slot = slots[rowIndex]
                anchor = .centered(id: id, matchOffset: docTop - (headerHeight + slot.top), matchHeight: matchHeight)
            }
            let room = max(0, viewportHeight - bottomInset)
            let target = matchHeight <= room ? docTop + matchHeight / 2 - room / 2 : docTop - 16
            setOffset(target)
            return true
        }
    }
}

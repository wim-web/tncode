import Carbon
import Combine
import SwiftUI

private struct ComposerFocusKey: FocusedValueKey {
    typealias Value = Bool
}

extension FocusedValues {
    var editingComposer: Bool? {
        get { self[ComposerFocusKey.self] }
        set { self[ComposerFocusKey.self] = newValue }
    }
}

struct ComposerTextField: NSViewRepresentable {
    enum Submission { case primary, alternate }

    let target: ComposerAttachmentTarget
    let placeholder: String
    @Binding var text: String
    let pasteboard: NSPasteboard
    let drop: AttachmentDropDestination
    let fileMentionRevision: Int?
    var identifier = "composer"
    var sendShortcut = ComposerSendShortcut.initial
    var isFollowingUp: () -> Bool = { false }
    var submit: ((Submission) -> Void)? = nil
    /// The `@`, `/`, `$` and `#` suggestions this field drives: the thread's composer and its side chats'.
    var commandMenu: ComposerCommandMenu? = nil
    var commandMenuContext = ComposerCommandMenu.Context()
    let foldPastedText: (String, Int) -> Bool

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.cell = Cell(textCell: "")
        field.allowsEditingTextAttributes = true
        field.delegate = context.coordinator
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = context.environment.t3Typography.promptNSFont
        field.cell?.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = Field.visibleLines
        field.registerForDraggedTypes(drop.dragTypes)
        field.setAccessibilityIdentifier(identifier)
        if let commandMenu {
            // A new field is another thread's composer; whatever menu the last one had is not this one's.
            DispatchQueue.main.async { [weak field] in
                guard let field, commandMenu.field === field else { return }
                commandMenu.reset(text: field.stringValue)
            }
        }
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        field.composerTarget = target
        field.pasteboardOverride = pasteboard.name == .general ? nil : pasteboard
        field.drop = drop
        field.foldPastedText = foldPastedText
        field.sendShortcut = sendShortcut
        field.keybindings = context.environment.keybindings
        field.isFollowingUp = isFollowingUp
        field.submit = submit
        field.commandMenu = commandMenu
        field.pullRequestActions = PullRequestLinkActions(environment: context.environment, pasteboard: pasteboard)
        let palette = T3Palette(context.environment.colorScheme, context.environment.t3Themes)
        let linkColor = NSColor(palette.link)
        if commandMenu?.field !== field { commandMenu?.field = field }
        commandMenu?.context = commandMenuContext
        field.isEnabled = context.environment.isEnabled
        let font = context.environment.t3Typography.promptNSFont
        let mentionAppearanceChanged = field.font != font || field.pullRequestLinkColor != linkColor
        field.pullRequestLinkColor = linkColor
        if field.font != font {
            field.font = font
            (field.currentEditor() as? NSTextView)?.font = font
            field.invalidateIntrinsicContentSize()
        }
        field.updatePlaceholder(placeholder)
        if let cell = field.cell as? Cell {
            let color = NSColor(palette.mutedForeground)
            if cell.placeholderColor != color {
                cell.placeholderColor = color
                field.needsDisplay = true
            }
        }
        let editor = field.currentEditor() as? Editor
        let draftChanged = !field.draftText.utf8.elementsEqual(text.utf8)
        if editor?.hasMarkedText() != true,
           draftChanged || (mentionAppearanceChanged && field.stringValue.contains("\u{FFFC}")) {
            let selection = draftChanged ? nil : editor?.selectedRange()
            field.replacingText = true
            if let formatted = field.formatMentions(in: text) {
                field.attributedStringValue = formatted
            } else {
                field.stringValue = text
            }
            if let selection { editor?.setSelectedRange(selection) }
            field.replacingText = false
            // Another draft starts at its first line. The editor follows its own caret.
            if draftChanged, editor == nil { field.scrollOffset = 0 }
            if draftChanged, let commandMenu {
                let displayed = editor?.string ?? field.stringValue
                // The draft changed outside the field (another thread, a restored stash, a send): no word is being typed.
                if commandMenu.isOpen {
                    DispatchQueue.main.async { commandMenu.reset(text: displayed) }
                } else {
                    commandMenu.reset(text: displayed)
                }
            }
        }
        if let fileMentionRevision, context.coordinator.fileMentionRevision != fileMentionRevision,
           editor?.hasMarkedText() != true {
            context.coordinator.fileMentionRevision = fileMentionRevision
            let end = NSRange(location: (editor?.string ?? field.stringValue).utf16.count, length: 0)
            if let editor {
                editor.setSelectedRange(end)
                editor.scrollRangeToVisible(end)
            } else {
                field.selectionOnFocus = { [weak field] in
                    field?.draftText.utf8.elementsEqual(text.utf8) == true ? end : nil
                }
            }
        }
        editor?.refreshPullRequestLinks()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: Field, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return field.fittedHeight(forWidth: width, remembering: true).map { CGSize(width: width, height: $0) }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ComposerTextField
        init(_ parent: ComposerTextField) { self.parent = parent }
        var fileMentionRevision: Int?

        private var undoObservation: AnyCancellable?

        func controlTextDidBeginEditing(_ notification: Notification) {
            guard let field = notification.object as? Field,
                  let editor = field.currentEditor() as? Editor else { return }
            editor.refreshPullRequestLinks()
            guard let manager = editor.undoManager else { return }
            // AppKit restores the field editor's storage on Undo without notifying the text field delegate.
            let center = NotificationCenter.default
            undoObservation = center.publisher(for: .NSUndoManagerDidUndoChange, object: manager)
                .merge(with: center.publisher(for: .NSUndoManagerDidRedoChange, object: manager))
                .sink { [weak self, weak field, weak editor] _ in
                    guard let self, let editor, field?.currentEditor() === editor,
                          !editor.hasMarkedText(), parent.text != editor.draftText else { return }
                    editor.didChangeText()
                }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if let field = notification.object as? Field { (field.cell as? Cell)?.editorEnded() }
            undoObservation = nil
        }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? Field {
                parent.text = field.draftText
                field.invalidateIntrinsicContentSize()
                if let editor = field.currentEditor() as? NSTextView, !editor.hasMarkedText() {
                    field.commandMenu?.update(text: editor.string, selection: editor.selectedRange())
                }
            }
        }
    }

    @MainActor
    struct FindSelection {
        private weak var field: Field?
        private let target: ComposerAttachmentTarget
        private let revision: Int
        private let range: NSRange

        init?(window: NSWindow?, model: WorkspaceModel) {
            guard let editor = window?.firstResponder as? Editor, !editor.hasMarkedText(),
                  let field = editor.owner, field.currentEditor() === editor,
                  let target = field.composerTarget, model.conversation?.id == target.threadID,
                  target == model.attachmentTarget(for: target.threadID),
                  editor.draftText.utf8.elementsEqual(model.draft.utf8) else { return nil }
            self.field = field
            self.target = target
            revision = model.composerRevision
            range = editor.selectedRange()
        }

        func restoreOnFocus(in model: WorkspaceModel) {
            guard let field, field.currentEditor() == nil else { return }
            field.selectionOnFocus = { [weak model, weak field] in
                guard let model, let field, model.composerRevision == revision,
                      model.conversation?.id == target.threadID, field.composerTarget == target,
                      target == model.attachmentTarget(for: target.threadID),
                      field.draftText.utf8.elementsEqual(model.draft.utf8),
                      NSMaxRange(range) <= field.stringValue.utf16.count else { return nil }
                return range
            }
        }
    }

    class Field: NSTextField {
        var composerTarget: ComposerAttachmentTarget?
        var selectionOnFocus: (() -> NSRange?)?
        var pasteboardOverride: NSPasteboard?
        var drop: AttachmentDropDestination?
        var foldPastedText: ((String, Int) -> Bool)?
        var sendShortcut = ComposerSendShortcut.initial
        var keybindings = KeybindingConfig.defaults
        var isFollowingUp: () -> Bool = { false }
        var submit: ((Submission) -> Void)?
        var commandMenu: ComposerCommandMenu?
        var pullRequestActions: PullRequestLinkActions?
        var pullRequestLinkColor: NSColor = .linkColor
        /// Set while the binding's text replaces the field's, so the caret moves it causes open no menu.
        var replacingText = false
        private var pendingEnabled: Bool?
        private var pendingPlaceholder: String?
        /// The heights SwiftUI was last given, by the width it asked about.
        private var fittedHeights: [CGFloat: CGFloat] = [:]
        private var measuredLine: (font: NSFont, height: CGFloat)?
        /// The lines the field grows to. A longer draft scrolls inside it.
        static let visibleLines = 7
        /// How far the text is scrolled while no field editor shows it. AppKit scrolls the editor in a clip view
        /// of its own and draws the text from its first line again once the editor has gone, so the field keeps
        /// the place here and draws from it.
        private var restingScroll: CGFloat = 0
        /// Whether the editor that shows the text now has been scrolled to `restingScroll`.
        private var editorHoldsScroll = false
        private let restingText = RestingText()

        override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

        private var lineHeight: CGFloat {
            guard let font else { return 0 }
            if measuredLine?.font != font {
                measuredLine = (font, ceil(NSLayoutManager().defaultLineHeight(for: font)))
            }
            return measuredLine?.height ?? 0
        }

        /// The height the text needs at `width`: at least the composer's two lines, at most `visibleLines`.
        func fittedHeight(forWidth width: CGFloat, remembering: Bool = false) -> CGFloat? {
            guard let cell, font != nil else { return nil }
            let maxHeight = CGFloat(Self.visibleLines) * lineHeight
            let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: maxHeight))
            let height = min(maxHeight, max(53.5, size.height))
            if remembering {
                // A live resize asks about a new width at every step.
                if fittedHeights.count >= 4 { fittedHeights.removeAll() }
                fittedHeights[width] = height
            }
            return height
        }

        /// AppKit and the coordinator invalidate the field's size for every typed character, and SwiftUI answers
        /// each one by laying the whole window out again, the transcript with it. It hears of a change only when
        /// the text needs a height other than the one it was given.
        override func invalidateIntrinsicContentSize() {
            if !fittedHeights.isEmpty,
               fittedHeights.allSatisfy({ fittedHeight(forWidth: $0.key) == $0.value }) { return }
            fittedHeights.removeAll()
            super.invalidateIntrinsicContentSize()
        }

        /// The clip view AppKit shows the field editor in. It follows the caret and nothing else moves it.
        private var editorClip: NSClipView? { currentEditor()?.superview as? NSClipView }

        /// How much of the text lies outside the field.
        private var scrollableHeight: CGFloat {
            guard bounds.width > 0 else { return 0 }
            let height = currentEditor()?.frame.height
                ?? restingText.height(of: attributedStringValue, width: bounds.width, dimmed: !isEnabled)
            return max(0, height - bounds.height)
        }

        /// Draws a text longer than the field from where it was scrolled to, once no editor shows it. False for a
        /// text that fits, which the cell draws.
        func drawRestingText(in frame: NSRect) -> Bool {
            guard currentEditor() == nil, scrollableHeight > 0 else { return false }
            restingText.draw(in: frame, from: scrollOffset)
            return true
        }

        /// How far the text is scrolled up from its first line, with or without an editor.
        var scrollOffset: CGFloat {
            get {
                if let clip = editorClip { return clip.bounds.minY - clip.frame.minY }
                return min(restingScroll, scrollableHeight)
            }
            set {
                // The first line needs no measuring.
                let offset = newValue > 0 ? min(newValue, scrollableHeight) : 0
                if let clip = editorClip {
                    clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.frame.minY + offset))
                } else if offset != restingScroll {
                    restingScroll = offset
                    needsDisplay = true
                }
            }
        }

        /// The editor has just come to show the text: it starts where the text was left.
        func handScrollToEditor() {
            guard !editorHoldsScroll, let editor = currentEditor() as? NSTextView, editorClip != nil else { return }
            editorHoldsScroll = true
            // The editor lays a long text out as it gets the time and grows as it goes. It has all of it now.
            if let container = editor.textContainer { editor.layoutManager?.ensureLayout(for: container) }
            scrollOffset = restingScroll
        }

        /// The editor is about to go: the cell draws from the place it was scrolled to.
        func keepScroll(of editor: NSText) {
            if let clip = editor.superview as? NSClipView { restingScroll = max(0, clip.bounds.minY - clip.frame.minY) }
            editorHoldsScroll = false
        }

        /// Scrolls the text by a wheel or trackpad event. False when the event moves nothing up or down or all of
        /// the text is in view, and the event goes on up the responder chain.
        func scrollText(with event: NSEvent) -> Bool {
            guard event.scrollingDeltaY != 0, scrollableHeight > 0 else { return false }
            handScrollToEditor()
            scrollOffset -= event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : lineHeight)
            return true
        }

        /// The editor's clip view has no scroll view to take the wheel, so its events come up to the field.
        override func scrollWheel(with event: NSEvent) {
            if !scrollText(with: event) { super.scrollWheel(with: event) }
        }

        var draftText: String {
            if let editor = currentEditor() as? Editor { return editor.draftText }
            let displayed = stringValue
            guard displayed.contains("\u{FFFC}") else { return displayed }
            return ComposerMentionText.source(from: attributedStringValue)
        }

        func formatMentions(in text: String) -> NSAttributedString? {
            guard let font else { return nil }
            return ComposerMentionText.formatted(text, font: font, textColor: textColor ?? .controlTextColor,
                                                 linkColor: pullRequestLinkColor)
        }

        /// Changing AppKit's placeholder restarts the field editor. During a SwiftUI update that can
        /// reenter the view graph through the input method, just like disabling the field below.
        func updatePlaceholder(_ placeholder: String) {
            pendingPlaceholder = placeholder == placeholderString ? nil : placeholder
            applyPendingPlaceholder()
        }

        private func applyPendingPlaceholder() {
            guard let placeholder = pendingPlaceholder, currentEditor() == nil else { return }
            pendingPlaceholder = nil
            placeholderString = placeholder
        }

        fileprivate func editorDidEnd() {
            guard pendingPlaceholder != nil else { return }
            DispatchQueue.main.async { [weak self] in self?.applyPendingPlaceholder() }
        }

        /// SwiftUI disables the composer while a message is in flight, during its view update. Disabling a
        /// field that is being edited ends editing, and the input method's teardown spins the run loop; inside
        /// the update that re-enters the view graph, which then loops on an AttributeGraph cycle and hangs the
        /// app. Such a change waits until the update has finished.
        override var isEnabled: Bool {
            get { super.isEnabled }
            set {
                if pendingEnabled != nil {
                    pendingEnabled = newValue
                } else if !newValue, super.isEnabled, currentEditor() != nil {
                    pendingEnabled = newValue
                    DispatchQueue.main.async { [weak self] in self?.applyPendingEnabled() }
                } else {
                    super.isEnabled = newValue
                }
            }
        }

        private func applyPendingEnabled() {
            guard let enabled = pendingEnabled else { return }
            pendingEnabled = nil
            super.isEnabled = enabled
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            drop?.operation(for: sender) ?? super.draggingEntered(sender)
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            drop?.operation(for: sender) ?? super.draggingUpdated(sender)
        }

        override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
            drop?.operation(for: sender).map { !$0.isEmpty } ?? super.prepareForDragOperation(sender)
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            drop?.receive(sender) ?? super.performDragOperation(sender)
        }

        override func draggingExited(_ sender: NSDraggingInfo?) {
            drop?.isTargeted(false)
            super.draggingExited(sender)
        }
    }

    final class Cell: NSTextFieldCell {
        private let editor = Editor()

        /// T3 Code draws the placeholder in the theme's muted-foreground rather than the dim system grey.
        var placeholderColor = NSColor.secondaryLabelColor

        override var placeholderAttributedString: NSAttributedString? {
            get {
                guard let text = placeholderString else { return nil }
                return NSAttributedString(string: text, attributes: [
                    .font: font ?? T3Typography().promptNSFont,
                    .foregroundColor: placeholderColor
                ])
            }
            set {}
        }

        override func select(withFrame rect: NSRect, in controlView: NSView, editor: NSText, delegate: Any?,
                             start: Int, length: Int) {
            let field = controlView as? Field
            let range = field?.selectionOnFocus?()
            field?.selectionOnFocus = nil
            super.select(withFrame: rect, in: controlView, editor: editor, delegate: delegate,
                         start: range?.location ?? start, length: range?.length ?? length)
            field?.handScrollToEditor()
            if let range { editor.scrollRangeToVisible(range) }
        }

        override func endEditing(_ editor: NSText) {
            let field = controlView as? Field
            field?.keepScroll(of: editor)
            super.endEditing(editor)
            field?.editorDidEnd()
        }

        override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
            if (controlView as? Field)?.drawRestingText(in: titleRect(forBounds: cellFrame)) == true { return }
            super.drawInterior(withFrame: cellFrame, in: controlView)
        }

        override func fieldEditor(for controlView: NSView) -> NSTextView? {
            editor.owner = controlView as? Field
            editor.isFieldEditor = true
            return editor
        }

        func editorEnded() { editor.endPullRequestEditing() }
    }

    final class Editor: PullRequestLinkTextView, NSGestureRecognizerDelegate {
        weak var owner: Field?
        private var pastingAsPlainText = false
        private var linkSource: NSString?
        private var linkColor: NSColor?
        private var pullRequestLinks: [PullRequestChatLink.Match] = []
        private var linkClick: NSClickGestureRecognizer?
        private var linkPress: (PullRequestChatLink, PullRequestChatLink.Destination)?

        var draftText: String {
            guard string.contains("\u{FFFC}"), let textStorage else { return string }
            return ComposerMentionText.source(from: textStorage)
        }

        func replaceCommand(in range: NSRange, with replacement: String) -> Bool {
            let formatted = owner?.formatMentions(in: replacement)
            let displayed = formatted?.string ?? replacement
            guard let textStorage, shouldChangeText(in: range, replacementString: displayed) else { return false }
            if let formatted {
                textStorage.replaceCharacters(in: range, with: formatted)
            } else {
                textStorage.replaceCharacters(in: range, with: replacement)
            }
            setSelectedRange(NSRange(location: range.location + displayed.utf16.count, length: 0))
            didChangeText()
            return true
        }

        override var pullRequestActions: PullRequestLinkActions? {
            guard !hasMarkedText(), owner?.currentEditor() === self else { return nil }
            return owner?.pullRequestActions
        }

        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            owner?.invalidateIntrinsicContentSize()
        }

        override func didChangeText() {
            super.didChangeText()
            refreshPullRequestLinks()
        }

        func endPullRequestEditing() {
            linkSource = nil
            setPullRequestLinkTracking(false)
        }

        func refreshPullRequestLinks() {
            guard !hasMarkedText(), let owner, owner.currentEditor() === self else { return }
            let color = owner.pullRequestLinkColor
            let source = string as NSString
            guard source != linkSource || color != linkColor else { return }
            let hadLinks = !pullRequestLinks.isEmpty
            if source != linkSource {
                linkSource = source
                pullRequestLinks = PullRequestChatLink.matches(in: string)
                setPullRequestLinkTracking(!pullRequestLinks.isEmpty)
            }
            linkColor = color
            if hadLinks {
                let full = NSRange(location: 0, length: source.length)
                layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: full)
                layoutManager?.removeTemporaryAttribute(.underlineStyle, forCharacterRange: full)
            }
            for match in pullRequestLinks {
                layoutManager?.addTemporaryAttributes([.foregroundColor: color, .underlineStyle: NSUnderlineStyle.single.rawValue],
                                                      forCharacterRange: match.range)
            }
            if linkClick == nil, !pullRequestLinks.isEmpty {
                let click = NSClickGestureRecognizer(target: self, action: #selector(followPullRequest(_:)))
                click.delegate = self
                addGestureRecognizer(click)
                linkClick = click
            }
        }

        override func pullRequestLink(at index: Int) -> PullRequestChatLink.Match? {
            pullRequestLinks.first { NSLocationInRange(index, $0.range) }
        }

        func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
            linkPress = nil
            guard gestureRecognizer === linkClick, event.type == .leftMouseDown, event.clickCount == 1,
                  pullRequestActions != nil,
                  let destination = PullRequestChatLink.destination(editing: true, modifiers: event.modifierFlags),
                  let match = pullRequestLink(at: event) else { return false }
            linkPress = (match.link, destination)
            return true
        }

        @objc private func followPullRequest(_ click: NSClickGestureRecognizer) {
            defer { linkPress = nil }
            guard let (link, destination) = linkPress,
                  let index = characterIndex(onGlyphAt: click.location(in: self)),
                  link == pullRequestLink(at: index)?.link else { return }
            dismissPullRequestPreview()
            pullRequestActions?.open(link.url, in: destination)
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            let menu = super.menu(for: event)
            guard pullRequestActions != nil, let link = pullRequestLink(at: event)?.link else { return menu }
            return addPullRequestMenu(to: menu ?? NSMenu(), for: link)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.modifierFlags.contains(.command), handleReturn(event) { return true }
            return super.performKeyEquivalent(with: event)
        }

        /// A click that starts editing lands on the text as the field showed it.
        override func mouseDown(with event: NSEvent) {
            owner?.handScrollToEditor()
            super.mouseDown(with: event)
        }

        override func keyDown(with event: NSEvent) {
            if let field = owner, field.currentEditor() === self, !hasMarkedText(),
               field.commandMenu?.handleKey(event) == true { return }
            if handleOppositeSend(event) { return }
            if !handleReturn(event) { super.keyDown(with: event) }
        }

        /// composer.sendAlternate: while a turn runs, queue instead of steering or the reverse, for one message.
        private func handleOppositeSend(_ event: NSEvent) -> Bool {
            guard let field = owner, let submit = field.submit, field.isEnabled, isEditable,
                  window?.firstResponder === self, field.currentEditor() === self, !hasMarkedText(),
                  field.isFollowingUp() else { return false }
            let context = KeybindingContext(composerFocus: true, turnRunning: true,
                                            composerRequiresModifier: field.sendShortcut.requiresModifier(for: string))
            guard field.keybindings.command(for: event, in: context) == .composerSendAlternate else { return false }
            if !event.isARepeat { submit(.alternate) }
            return true
        }

        override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
            super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
            guard !stillSelecting, let field = owner, !field.replacingText, field.currentEditor() === self,
                  !hasMarkedText(), let menu = field.commandMenu else { return }
            menu.update(text: string, selection: selectedRange())
        }

        private func handleReturn(_ event: NSEvent) -> Bool {
            guard event.keyCode == kVK_Return || event.keyCode == kVK_ANSI_KeypadEnter,
                  let field = owner, let submit = field.submit, field.isEnabled, isEditable,
                  window?.firstResponder === self, field.currentEditor() === self, !hasMarkedText() else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .control, .shift, .option])
            let needsModifier = field.sendShortcut.requiresModifier(for: string)
            if modifiers == .command || modifiers == .control || (modifiers.isEmpty && !needsModifier) {
                if !event.isARepeat { submit(.primary) }
            } else if !modifiers.contains(.command) {
                insertNewlineIgnoringFieldEditor(nil)
            } else {
                return false
            }
            return true
        }

        override func paste(_ sender: Any?) {
            guard let board = owner?.pasteboardOverride else { return super.paste(sender) }
            if isEditable { _ = readSelection(from: board) }
        }

        override func pasteAsPlainText(_ sender: Any?) {
            pastingAsPlainText = true
            defer { pastingAsPlainText = false }
            guard let board = owner?.pasteboardOverride else { return super.pasteAsPlainText(sender) }
            if isEditable, board.availableType(from: [.string]) != nil {
                _ = readSelection(from: board, type: .string)
            }
        }

        override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
            if let board = owner?.pasteboardOverride {
                switch item.action {
                case #selector(paste(_:)):
                    return isEditable && board.availableType(from: readablePasteboardTypes) != nil
                case #selector(pasteAsPlainText(_:)):
                    return isEditable && board.availableType(from: [.string]) != nil
                default: break
                }
            }
            return super.validateUserInterfaceItem(item)
        }

        override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
            AttachmentDropDestination.types + [.string] + super.readablePasteboardTypes.filter { $0 != .string }
        }

        /// A text view offers its selection as plain text under the pasteboard's older name, and writes nothing
        /// when asked for `.string`.
        private static let plainText: Set<NSPasteboard.PasteboardType> = [.string, .init("NSStringPboardType")]

        /// Plain text alone: a mention is copied as the text that makes it and not as its picture. With no type
        /// left, Copy would empty the clipboard and Cut would delete the selection without keeping it.
        override var writablePasteboardTypes: [NSPasteboard.PasteboardType] {
            super.writablePasteboardTypes.filter(Self.plainText.contains)
        }

        override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            guard Self.plainText.contains(type), let textStorage, string.contains("\u{FFFC}") else {
                return super.writeSelection(to: pasteboard, type: type)
            }
            let text = selectedRanges.map { ComposerMentionText.source(from: textStorage, in: $0.rangeValue) }
            return pasteboard.setString(text.joined(separator: "\n"), forType: type)
        }

        override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            if takeAttachment(from: pasteboard) { return true }
            if type == .string, let text = pasteboard.string(forType: .string),
               let formatted = owner?.formatMentions(in: text) {
                insertText(formatted, replacementRange: selectedRange())
                return true
            }
            return super.readSelection(from: pasteboard, type: type)
        }

        private func takeAttachment(from pasteboard: NSPasteboard) -> Bool {
            guard !pastingAsPlainText else { return false }
            if let drop = owner?.drop, pasteboard.availableType(from: AttachmentDropDestination.types) != nil {
                _ = drop.receiveItems(from: pasteboard)
                return true
            }
            guard let fold = owner?.foldPastedText, let text = pasteboard.string(forType: .string) else { return false }
            let selection = selectedRange()
            let selectedLength = textStorage.map { ComposerMentionText.source(from: $0, in: selection).utf16.count }
                ?? selection.length
            let inlineLength = draftText.utf16.count - selectedLength + text.utf16.count
            return fold(text, inlineLength)
        }

        override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
            super.acceptableDragTypes + (owner?.drop?.dragTypes ?? AttachmentDropDestination.types)
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            owner?.drop?.operation(for: sender) ?? super.draggingEntered(sender)
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            owner?.drop?.operation(for: sender) ?? super.draggingUpdated(sender)
        }

        override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
            owner?.drop?.operation(for: sender).map { !$0.isEmpty } ?? super.prepareForDragOperation(sender)
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            owner?.drop?.receive(sender) ?? super.performDragOperation(sender)
        }

        override func draggingExited(_ sender: NSDraggingInfo?) {
            owner?.drop?.isTargeted(false)
            super.draggingExited(sender)
        }
    }
}

/// A draft laid out as the field editor lays it out, for a field no editor is in. The cell's own drawing wraps a long
/// paragraph at other words than the editor does, starts at the first line and stops at the field's line limit.
@MainActor
private final class RestingText {
    private let storage = NSTextStorage()
    private let layout = NSLayoutManager()
    private let container = NSTextContainer(size: NSSize(width: 0, height: 10_000_000))
    private var shown: (text: NSAttributedString, dimmed: Bool)?

    init() {
        // What a field editor leaves beside its text.
        container.lineFragmentPadding = 2
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
    }

    /// The height `text` takes at `width`. Asking again about the same text costs a comparison.
    func height(of text: NSAttributedString, width: CGFloat, dimmed: Bool) -> CGFloat {
        if container.size.width != width { container.size = NSSize(width: width, height: container.size.height) }
        if shown?.dimmed != dimmed || shown?.text.isEqual(to: text) != true {
            shown = (text, dimmed)
            storage.setAttributedString(text)
            if dimmed {
                storage.addAttribute(.foregroundColor, value: NSColor.disabledControlTextColor,
                                     range: NSRange(location: 0, length: storage.length))
            }
        }
        layout.ensureLayout(for: container)
        return ceil(layout.usedRect(for: container).height)
    }

    /// Draws the text last measured into `frame`, `offset` below its first line.
    func draw(in frame: NSRect, from offset: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(rect: frame).addClip()
        let origin = NSPoint(x: frame.minX, y: frame.minY - offset)
        let visible = NSRect(x: 0, y: offset, width: frame.width, height: frame.height)
        layout.drawGlyphs(forGlyphRange: layout.glyphRange(forBoundingRect: visible, in: container), at: origin)
    }
}

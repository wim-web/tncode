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
        field.maximumNumberOfLines = 7
        field.registerForDraggedTypes(drop.dragTypes)
        field.setAccessibilityIdentifier(identifier)
        if let commandMenu {
            // A new field is another thread's composer; whatever menu the last one had is not this one's.
            DispatchQueue.main.async { [text] in commandMenu.reset(text: text) }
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
        field.pullRequestLinkColor = NSColor(palette.link)
        if commandMenu?.field !== field { commandMenu?.field = field }
        commandMenu?.context = commandMenuContext
        field.isEnabled = context.environment.isEnabled
        let font = context.environment.t3Typography.promptNSFont
        if field.font != font {
            field.font = font
            (field.currentEditor() as? NSTextView)?.font = font
            field.invalidateIntrinsicContentSize()
        }
        field.placeholderString = placeholder
        if let cell = field.cell as? Cell {
            let color = NSColor(palette.mutedForeground)
            if cell.placeholderColor != color {
                cell.placeholderColor = color
                field.needsDisplay = true
            }
        }
        let editor = field.currentEditor() as? NSTextView
        if field.stringValue != text, editor?.hasMarkedText() != true {
            field.replacingText = true
            field.stringValue = text
            field.replacingText = false
            if let commandMenu {
                // The draft changed outside the field (another thread, a restored stash, a send): no word is being typed.
                if commandMenu.isOpen {
                    DispatchQueue.main.async { [text] in commandMenu.reset(text: text) }
                } else {
                    commandMenu.reset(text: text)
                }
            }
        }
        if let fileMentionRevision, context.coordinator.fileMentionRevision != fileMentionRevision,
           editor?.hasMarkedText() != true {
            context.coordinator.fileMentionRevision = fileMentionRevision
            let end = NSRange(location: text.utf16.count, length: 0)
            if let editor {
                editor.setSelectedRange(end)
                editor.scrollRangeToVisible(end)
            } else {
                field.selectionOnFocus = { [weak field] in
                    field?.stringValue.utf8.elementsEqual(text.utf8) == true ? end : nil
                }
            }
        }
        (editor as? Editor)?.refreshPullRequestLinks()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: Field, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, let cell = field.cell, let font = field.font else { return nil }
        let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: font))
        let maxHeight = CGFloat(field.maximumNumberOfLines) * lineHeight
        let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: maxHeight))
        return CGSize(width: width, height: min(maxHeight, max(53.5, size.height)))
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
                          !editor.hasMarkedText(), parent.text != editor.string else { return }
                    editor.didChangeText()
                }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            if let field = notification.object as? Field { (field.cell as? Cell)?.editorEnded() }
            undoObservation = nil
        }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? Field {
                parent.text = field.stringValue
                field.invalidateIntrinsicContentSize()
                if let editor = field.currentEditor() as? NSTextView {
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
                  editor.string.utf8.elementsEqual(model.draft.utf8) else { return nil }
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
                      field.stringValue.utf8.elementsEqual(model.draft.utf8),
                      NSMaxRange(range) <= field.stringValue.utf16.count else { return nil }
                return range
            }
        }
    }

    final class Field: NSTextField {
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

        override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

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

        override var pullRequestActions: PullRequestLinkActions? {
            guard !hasMarkedText(), owner?.currentEditor() === self else { return nil }
            return owner?.pullRequestActions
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
                  let menu = field.commandMenu else { return }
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
            AttachmentDropDestination.types + super.readablePasteboardTypes
        }

        override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
            takeAttachment(from: pasteboard) || super.readSelection(from: pasteboard, type: type)
        }

        private func takeAttachment(from pasteboard: NSPasteboard) -> Bool {
            guard !pastingAsPlainText else { return false }
            if let drop = owner?.drop, pasteboard.availableType(from: AttachmentDropDestination.types) != nil {
                _ = drop.receiveItems(from: pasteboard)
                return true
            }
            guard let fold = owner?.foldPastedText, let text = pasteboard.string(forType: .string) else { return false }
            let inlineLength = string.utf16.count - selectedRange().length + text.utf16.count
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

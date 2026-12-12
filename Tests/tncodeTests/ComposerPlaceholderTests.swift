import AppKit
import XCTest
@testable import tncode

@MainActor
final class ComposerPlaceholderTests: XCTestCase {
    private let ready = "Ask anything..."
    private let setup = "You can type once setup finishes"

    func testStartingWorktreeSetupDoesNotEndEditingDuringTheViewUpdate() async {
        let field = editingField()
        XCTAssertEqual(field.placeholderString, ready)
        XCTAssertNotNil(field.currentEditor())

        field.isEnabled = false
        field.updatePlaceholder(setup)
        XCTAssertEqual(field.editor.detachments, 0, "AppKit ended editing inside the SwiftUI update.")
        XCTAssertEqual(field.placeholderString, ready)
        await nextMainQueueTurn()
        XCTAssertFalse(field.isEnabled)
        await nextMainQueueTurn()
        XCTAssertEqual(field.placeholderString, setup)
    }

    func testRevertingThePlaceholderDuringEditingCancelsThePendingChange() async {
        let field = editingField()
        field.updatePlaceholder(setup)
        field.updatePlaceholder(ready)
        await nextMainQueueTurn()
        XCTAssertEqual(field.editor.detachments, 0)
        field.cell?.endEditing(field.editor)
        await nextMainQueueTurn()
        XCTAssertEqual(field.placeholderString, ready)
    }

    func testEditingKeepsTheLatestPlaceholderUntilTheEditorCloses() async {
        let field = editingField()
        field.updatePlaceholder("Preparing")
        field.updatePlaceholder(setup)
        await nextMainQueueTurn()
        XCTAssertEqual(field.editor.detachments, 0)
        field.cell?.endEditing(field.editor)
        await nextMainQueueTurn()
        XCTAssertEqual(field.placeholderString, setup)
    }

    private func editingField() -> EditingField {
        let field = EditingField(frame: NSRect(x: 0, y: 0, width: 320, height: 55))
        let cell = ComposerTextField.Cell(textCell: "")
        field.cell = cell
        field.isEditable = true
        field.updatePlaceholder(ready)
        field.editor.isFieldEditor = true
        cell.select(withFrame: field.bounds, in: field, editor: field.editor, delegate: field, start: 0, length: 0)
        return field
    }

    private func nextMainQueueTurn() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    private final class EditingField: ComposerTextField.Field {
        let editor = Editor()
        override func currentEditor() -> NSText? { editor.superview == nil ? nil : editor }
    }

    private final class Editor: NSTextView {
        var detachments = 0
        override func viewWillMove(toSuperview newSuperview: NSView?) {
            if superview != nil && newSuperview == nil { detachments += 1 }
            super.viewWillMove(toSuperview: newSuperview)
        }
    }
}

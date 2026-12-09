import XCTest
@testable import tncode

final class SettingsFieldDraftTests: XCTestCase {
    private let old = "~/.local/share/aquaproj-aqua/bin/claud"
    private let fixed = "~/.local/share/aquaproj-aqua/bin/claude"

    /// The order a Binary path edit went in, as a traced build recorded it: the field reports its text when it
    /// gains focus, the typed text, the save, then its text again from before the save.
    func testWriteBackAfterSavingDoesNotBringBackTheOldValue() {
        var draft = SettingsFieldDraft()
        draft.edit(old, over: old)
        XCTAssertNil(draft.text)
        draft.edit(fixed, over: old)
        XCTAssertEqual(draft.shown(over: old), fixed)

        XCTAssertEqual(draft.finish(over: old), fixed)
        // The field still reads the stored value it had before the save, and writes it back.
        draft.edit(old, over: old)

        XCTAssertNil(draft.text)
        XCTAssertEqual(draft.shown(over: fixed), fixed)
        // Leaving the page saves again; nothing is left to store.
        XCTAssertNil(draft.finish(over: fixed))
    }

    func testFinishStoresOnlyAChangedValue() {
        var draft = SettingsFieldDraft()
        XCTAssertNil(draft.finish(over: old))

        draft.edit(fixed, over: old)
        draft.edit(old, over: old)
        XCTAssertNil(draft.finish(over: old), "Typing the stored value back is no change")
        XCTAssertNil(draft.text)

        draft.edit("", over: old)
        XCTAssertEqual(draft.finish(over: old), "", "Clearing the field is a change")
    }
}

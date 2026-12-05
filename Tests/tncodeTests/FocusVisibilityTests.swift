import AppKit
import Carbon
import XCTest
@testable import tncode

final class FocusVisibilityTests: XCTestCase {
    func testClicksHideFocusRingsAndPlainKeysShowThem() throws {
        func key(_ code: Int, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                           windowNumber: 0, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false,
                                           keyCode: UInt16(code)))
        }
        func click(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                             windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }

        XCTAssertEqual(FocusVisibility.isKeyboardInput(try key(kVK_Tab, "\t")), true)
        XCTAssertEqual(FocusVisibility.isKeyboardInput(try key(kVK_Tab, "\t", .shift)), true)
        XCTAssertEqual(FocusVisibility.isKeyboardInput(try key(kVK_Escape, "\u{1b}")), true)
        XCTAssertNil(FocusVisibility.isKeyboardInput(try key(kVK_ANSI_V, "v", .command)))
        XCTAssertNil(FocusVisibility.isKeyboardInput(try key(kVK_ANSI_K, "k", .control)))
        XCTAssertEqual(FocusVisibility.isKeyboardInput(try click(.leftMouseDown)), false)
        XCTAssertEqual(FocusVisibility.isKeyboardInput(try click(.rightMouseDown)), false)
        XCTAssertNil(FocusVisibility.isKeyboardInput(try click(.leftMouseUp)))
    }
}

import AppKit
import XCTest

/// Skips a test that creates AppKit windows unless it runs in a separate test desktop.
///
/// Placing a window outside every display does not keep it off the user's desktop.
/// Key focus, sheets, menus, popovers, and child windows still reach the screen and keyboard.
/// Call this before `finishLaunching()` and before creating any `NSWindow` or `NSPanel`.
func requireTestDesktop() throws {
    guard ProcessInfo.processInfo.environment["TNCODE_TEST_DESKTOP"] == "dedicated" else {
        throw XCTSkip(testDesktopSkipMessage)
    }
}

let testDesktopSkipMessage = "This test creates AppKit windows. Run it in a separate test desktop with TNCODE_TEST_DESKTOP=dedicated."

/// Opt-in offscreen snapshot session gated by `TNCODE_DESIGN_SNAPSHOTS`.
/// Centralizes the only deferred, never-shown `NSWindow` allowed outside `requireTestDesktop()`.
@MainActor
struct DesignSnapshotSession {
    let directory: URL

    private init(directory: URL) {
        self.directory = directory
    }

    static func open() throws -> Self {
        guard let output = ProcessInfo.processInfo.environment["TNCODE_DESIGN_SNAPSHOTS"] else {
            throw XCTSkip("Set TNCODE_DESIGN_SNAPSHOTS to render design snapshots.")
        }
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.prohibited)
        return Self(directory: directory)
    }

    func makeOffscreenWindow(size: NSSize, styleMask: NSWindow.StyleMask = [.titled],
                             appearance: NSAppearance? = nil) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .init(x: -10000, y: -10000), size: size),
                              styleMask: styleMask, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = appearance
        return window
    }
}

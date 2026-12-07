import SwiftUI

struct WindowKeyMonitor: NSViewRepresentable {
    var includesPopoverFieldEditor = false
    let handle: (NSEvent, NSWindow) -> Bool

    final class Coordinator {
        var monitor: Any?
        var handle: (NSEvent, NSWindow) -> Bool

        init(handle: @escaping (NSEvent, NSWindow) -> Bool) {
            self.handle = handle
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(handle: handle) }

    func makeNSView(context: Context) -> NSView {
        DiagnosticActivity.shared.count("WindowKeyMonitor.makeNSView")
        let anchor = WindowKeyMonitorAnchor()
        anchor.popupDepth = context.environment.t3PopupDepth
        let coordinator = context.coordinator
        coordinator.monitor = Self.observeKeys(in: anchor, includesPopoverFieldEditor: includesPopoverFieldEditor) {
            [weak coordinator] event, window in coordinator?.handle(event, window) == true
        }
        return anchor
    }

    /// While a T3 popup is open in the window, only monitors inside the innermost popup see keys, so a menu's
    /// arrow keys and Escape do not also reach the screen under it.
    static func observeKeys(in anchor: NSView, includesPopoverFieldEditor: Bool,
                            handle: @escaping (NSEvent, NSWindow) -> Bool) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak anchor] event in
            guard let anchor, let window = anchor.window, let target = event.window,
                  window === target || (includesPopoverFieldEditor && window.sharesFieldEditor(withKeyParent: target)),
                  T3PopupStack.depth(in: window) <= ((anchor as? WindowKeyMonitorAnchor)?.popupDepth ?? 0),
                  handle(event, window) else { return event }
            return nil
        }
    }

    func updateNSView(_ view: NSView, context: Context) {
        DiagnosticActivity.shared.count("WindowKeyMonitor.updateNSView")
        (view as? WindowKeyMonitorAnchor)?.popupDepth = context.environment.t3PopupDepth
        context.coordinator.handle = handle
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        DiagnosticActivity.shared.count("WindowKeyMonitor.dismantleNSView")
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }
}

/// The browser's `:focus-visible` for T3 Code's `focus-visible:` rings. A click focuses a control without a ring,
/// and the next key press shows it, so focus a click left behind does not stay outlined.
@MainActor
final class FocusVisibility: ObservableObject {
    static let shared = FocusVisibility()
    @Published var fromKeyboard = false
    private var monitor: Any?

    private init() {
        // It only watches: every event goes on to the window, so popups' own monitors still see their keys.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            event in
            if let keyboard = Self.isKeyboardInput(event) {
                MainActor.assumeIsolated {
                    let visibility = FocusVisibility.shared
                    if visibility.fromKeyboard != keyboard { visibility.fromKeyboard = keyboard }
                }
            }
            return event
        }
        countChanges(as: "FocusVisibility change")
    }

    /// Whether the event moves focus by keyboard (true) or pointer (false); a shortcut with ⌘, ⌥ or ⌃ is neither,
    /// as in browsers.
    nonisolated static func isKeyboardInput(_ event: NSEvent) -> Bool? {
        switch event.type {
        case .keyDown: event.modifierFlags.isDisjoint(with: [.command, .option, .control]) ? true : nil
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: false
        default: nil
        }
    }
}

extension View {
    /// The system focus ring only while focus came from the keyboard (`FocusVisibility`).
    func focusVisibleRing() -> some View {
        let _ = DiagnosticActivity.shared.count("View.focusVisibleRing")
        return modifier(FocusVisibleRing())
    }
}

private struct FocusVisibleRing: ViewModifier {
    @ObservedObject private var visibility = FocusVisibility.shared

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("FocusVisibleRing.body")
        content.focusEffectDisabled(!visibility.fromKeyboard)
    }
}

/// Carries how deep in T3 popups the monitor sits (`EnvironmentValues.t3PopupDepth`).
final class WindowKeyMonitorAnchor: NSView {
    var popupDepth = 0
}

private extension NSWindow {
    func sharesFieldEditor(withKeyParent target: NSWindow) -> Bool {
        // AppKit can keep the workspace key while its first responder edits text inside the popover.
        guard target === parent, target === NSApp.keyWindow,
              let editor = firstResponder as? NSTextView, editor.isFieldEditor else { return false }
        return editor === target.firstResponder && editor.window === self
    }
}

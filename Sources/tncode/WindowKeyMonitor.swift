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
        (view as? WindowKeyMonitorAnchor)?.popupDepth = context.environment.t3PopupDepth
        context.coordinator.handle = handle
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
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

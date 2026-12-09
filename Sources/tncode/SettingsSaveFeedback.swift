import SwiftUI

/// Settings stored from a row's fields, counted so the row can show "Saved" by its title.
struct SettingsSavedKey: PreferenceKey {
    static let defaultValue = 0

    static func reduce(value: inout Int, nextValue: () -> Int) { value += nextValue() }
}

private struct SettingsSavedReporter<Value: Equatable>: ViewModifier {
    let value: Value
    @State private var saves = 0

    func body(content: Content) -> some View {
        content
            .onChange(of: value) { saves += 1 }
            .preference(key: SettingsSavedKey.self, value: saves)
    }
}

extension View {
    /// The settings row around this field shows "Saved" by its title each time `value`, the stored setting, changes.
    /// A rejected edit leaves the stored value as it was, so the row shows nothing.
    func settingsSaved<Value: Equatable>(_ value: Value) -> some View {
        modifier(SettingsSavedReporter(value: value))
    }
}

/// "✓ Saved" next to a row title for two seconds after the row's setting is stored.
struct SettingsSavedLabel: View {
    let saves: Int
    /// The row creates the label on its first save, so it starts shown.
    @State private var visible = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        ZStack {
            if visible {
                HStack(spacing: 4) {
                    LucideIcon(.check, size: 12)
                    Text("Saved")
                }
                .t3Font(size: 12)
                .foregroundStyle(T3Palette(colorScheme, t3Themes).success)
                .fixedSize()
                .transition(.opacity)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings-saved")
            }
        }
        .task(id: saves) {
            visible = true
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
                .announcement: String(localized: "Saved"),
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { visible = false }
        }
    }
}

/// Ends text editing in Settings when a click lands outside the field being edited, as a browser blurs an input.
/// AppKit keeps a field focused through clicks on empty space, buttons and switches, so a field that saves when
/// focus leaves would otherwise keep its edit unsaved while it looks done.
struct SettingsClickOutsideEndsEditing: NSViewRepresentable {
    final class Anchor: NSView {
        /// Popups opened from Settings sit deeper than this.
        var popupDepth = 0

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    final class Coordinator {
        var monitor: Any?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let anchor = Anchor()
        anchor.popupDepth = context.environment.t3PopupDepth
        // It only watches: the click still goes on to what it landed on, after the field has saved.
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak anchor] event in
            // Clicks while a select, menu or popover is open belong to that popup, and keep its search field editing.
            if let anchor, let window = anchor.window, event.window === window,
               T3PopupStack.depth(in: window) <= anchor.popupDepth {
                Self.endEditing(in: window, unlessAt: event.locationInWindow)
            }
            return event
        }
        return anchor
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? Anchor)?.popupDepth = context.environment.t3PopupDepth
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    /// Resigns the editable text view that has focus in `window` unless `point` (window coordinates) is on it.
    static func endEditing(in window: NSWindow, unlessAt point: NSPoint) {
        guard let text = window.firstResponder as? NSTextView, text.isEditable else { return }
        let field: NSView = text.isFieldEditor ? (text.delegate as? NSView ?? text) : (text.enclosingScrollView ?? text)
        // The field chrome pads the text area by up to 11pt across and a few points down.
        guard !field.bounds.insetBy(dx: -12, dy: -8).contains(field.convert(point, from: nil)) else { return }
        window.makeFirstResponder(nil)
    }
}

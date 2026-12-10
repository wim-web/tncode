import AppKit
import SwiftUI

extension View {
    /// T3 Code's modals and popovers appear by fading in while they grow from just under full size.
    ///
    /// SwiftUI scales the AppKit views inside along with the rest. At each size on the way a scroll view moves its
    /// content by a fraction of a point, and a focused field places its editor the same way. Nothing puts them
    /// back when the view reaches full size, so on a 1x display their text stays blurred until the view closes.
    /// `ScaleTransitionSettle` puts them back.
    func t3ScaleTransition(from scale: CGFloat, anchor: UnitPoint = .center, enabled: Bool = true) -> some View {
        background { ScaleTransitionSettle().frame(width: 0, height: 0).accessibilityHidden(true) }
            .transition(enabled ? .opacity.combined(with: .scale(scale: scale, anchor: anchor)) : .identity)
    }
}

/// Watches the scale a transition puts on the view it sits in. When the scale ends, it moves the scroll views
/// and the field editor that were laid out under the scale back onto whole pixels.
struct ScaleTransitionSettle: NSViewRepresentable {
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {}

    final class Anchor: NSView {
        private var timer: Timer?
        private var started: Date?
        private var sawScale = false
        private var passes = 0
        private let scrolls = NSHashTable<NSScrollView>.weakObjects()
        private weak var field: NSTextField?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Once, when the view first appears. SwiftUI may move it between parents while the scale runs.
            guard window != nil, started == nil else { return }
            started = Date()
            let timer = Timer(timeInterval: 1 / 60.0, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    if let self { self.check() } else { timer.invalidate() }
                }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
        }

        private func check() {
            guard let started else { return }
            if let window {
                if Self.isScaled(self) {
                    sawScale = true
                    collect(in: window)
                } else if sawScale {
                    // Twice: SwiftUI may place the views once more in the frame the scale ends.
                    settle(in: window)
                    passes += 1
                }
            }
            // A view that appears without the animation never shows a scale.
            let waited = Date().timeIntervalSince(started)
            if passes >= 2 || waited > (sawScale ? 10 : 2) {
                timer?.invalidate()
                timer = nil
            }
        }

        private static func isScaled(_ view: NSView) -> Bool {
            let unit = view.convert(NSSize(width: 1, height: 1), to: nil)
            return abs(abs(unit.width) - 1) > 0.000_001 || abs(abs(unit.height) - 1) > 0.000_001
        }

        private func collect(in window: NSWindow) {
            func visit(_ view: NSView) {
                if let scroll = view as? NSScrollView, Self.isScaled(scroll) { scrolls.add(scroll) }
                view.subviews.forEach(visit)
            }
            window.contentView.map(visit)
            if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
               let field = editor.delegate as? NSTextField, Self.isScaled(field) {
                self.field = field
            }
        }

        private func settle(in window: NSWindow) {
            let scale = window.backingScaleFactor
            for scroll in scrolls.allObjects where scroll.window === window && !Self.isScaled(scroll) {
                let clip = scroll.contentView
                let origin = clip.bounds.origin
                let whole = NSPoint(x: (origin.x * scale).rounded() / scale, y: (origin.y * scale).rounded() / scale)
                guard whole != origin else { continue }
                clip.scroll(to: whole)
                scroll.reflectScrolledClipView(clip)
            }
            // Selecting the field's text again makes AppKit place its editor again; the selection is put back.
            if let field, let editor = window.firstResponder as? NSTextView, editor.delegate === field,
               !editor.hasMarkedText() {
                let selection = editor.selectedRange()
                field.selectText(nil)
                field.currentEditor()?.selectedRange = selection
            }
            field = nil
        }
    }
}

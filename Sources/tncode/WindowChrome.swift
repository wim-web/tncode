import AppKit
import SwiftUI

/// Matches T3 Code's `hiddenInset` window: no visible title bar, content under the title bar area,
/// and traffic lights centred in the 52pt strip shared by the sidebar and the chat header.
///
/// SwiftUI can turn the title bar opaque again after the window opens. On macOS 26 an opaque title bar
/// draws a blurred band over the whole 52pt strip and hides the chat header, so the probe watches the
/// window and restores the hidden title bar whenever it changes.
struct WindowChrome: NSViewRepresentable {
    static let trafficLightOrigin = CGPoint(x: 16, y: 19)
    static let bandHeight: CGFloat = 52

    func makeNSView(context: Context) -> Probe {
        DiagnosticActivity.shared.count("WindowChrome.makeNSView")
        return Probe()
    }

    func updateNSView(_ view: Probe, context: Context) {
        DiagnosticActivity.shared.count("WindowChrome.updateNSView")
        view.apply()
    }

    final class Probe: NSView {
        private var observers: [NSObjectProtocol] = []
        private var chromeObservations: [NSKeyValueObservation] = []
        /// AppKit lays the title bar out again on some window updates (switching threads, for one) and puts the
        /// traffic lights back at their standard spot. Watching their frames lets the probe move them back in the
        /// same pass, before the window draws, instead of on SwiftUI's next update a frame later.
        private var frameObservers: [NSObjectProtocol] = []
        private weak var watchedContainer: NSView?
        /// Moving a button posts its own frame change; this keeps that from starting another layout.
        private var layingOutTrafficLights = false

        override func viewDidMoveToWindow() {
            DiagnosticActivity.shared.count("Probe.viewDidMoveToWindow")
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            chromeObservations = []
            guard let window else { return }
            for name in [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                         NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification,
                         NSWindow.didBecomeMainNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                    [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                })
            }
            // Hide the title again before the window draws: restoring on the next run loop pass let the window
            // title and the standard traffic lights flash over the sidebar header for a frame or two.
            chromeObservations = [
                window.observe(\.titlebarAppearsTransparent) { [weak self] _, _ in self?.reapplyNow() },
                window.observe(\.titleVisibility) { [weak self] _, _ in self?.reapplyNow() },
                window.observe(\.styleMask) { [weak self] _, _ in self?.scheduleReapply() },
            ]
            apply()
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
            frameObservers.forEach(NotificationCenter.default.removeObserver)
        }

        private func watchTitlebarFrames() {
            guard let window, let close = window.standardWindowButton(.closeButton),
                  let container = close.superview?.superview, container !== watchedContainer else { return }
            frameObservers.forEach(NotificationCenter.default.removeObserver)
            frameObservers = []
            watchedContainer = container
            let views = [container, close.superview, close, window.standardWindowButton(.miniaturizeButton),
                         window.standardWindowButton(.zoomButton)].compactMap { $0 }
            for view in views {
                view.postsFrameChangedNotifications = true
                // No queue: the notification arrives while AppKit is still laying the title bar out.
                frameObservers.append(NotificationCenter.default.addObserver(
                    forName: NSView.frameDidChangeNotification, object: view, queue: nil) { [weak self] _ in
                    MainActor.assumeIsolated { self?.layoutTrafficLights() }
                })
            }
        }

        private var reapplying = false

        /// Title visibility and transparency are restored at once; apply() writes only values that differ, so the
        /// observers it wakes find nothing left to change.
        private nonisolated func reapplyNow() {
            MainActor.assumeIsolated {
                guard !reapplying else { return }
                reapplying = true
                defer { reapplying = false }
                apply()
            }
        }

        /// Runs after the change that triggered it, so the window is not edited while it is still notifying.
        private nonisolated func scheduleReapply() {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.apply() }
            }
        }

        func apply() {
            // Called for the window's notifications, and writes to the window: counted, so one waking the other
            // without end shows in the log.
            DiagnosticActivity.shared.count("WindowChrome.apply")
            guard let window, window.styleMask.contains(.titled) else { return }
            // Only write values that differ, so the observers above do not wake themselves up.
            if window.titleVisibility != .hidden { window.titleVisibility = .hidden }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            if !window.styleMask.contains(.fullSizeContentView) {
                window.styleMask.insert(.fullSizeContentView)
            }
            if window.isMovableByWindowBackground { window.isMovableByWindowBackground = false }
            watchTitlebarFrames()
            layoutTrafficLights()
        }

        override func layout() {
            DiagnosticActivity.shared.count("Probe.layout")
            super.layout()
            layoutTrafficLights()
        }

        /// The standard distance between traffic lights on this macOS (23pt on macOS 26), read once from a window
        /// that is never shown. Reading it from the live buttons picked up AppKit's half-finished layout and squeezed
        /// them together.
        private static let nativeButtonSpacing: CGFloat = {
            let reference = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: false)
            reference.isReleasedWhenClosed = false
            reference.contentView?.superview?.layoutSubtreeIfNeeded()
            guard let close = reference.standardWindowButton(.closeButton),
                  let miniaturize = reference.standardWindowButton(.miniaturizeButton) else { return 20 }
            let spacing = miniaturize.frame.minX - close.frame.minX
            return spacing > close.frame.width ? spacing : close.frame.width + 6
        }()

        func layoutTrafficLights() {
            DiagnosticActivity.shared.count("WindowChrome.layoutTrafficLights")
            guard !layingOutTrafficLights else { return }
            layingOutTrafficLights = true
            defer { layingOutTrafficLights = false }
            guard let window, !window.styleMask.contains(.fullScreen),
                  let close = window.standardWindowButton(.closeButton),
                  let miniaturize = window.standardWindowButton(.miniaturizeButton),
                  let zoom = window.standardWindowButton(.zoomButton),
                  let container = close.superview?.superview else { return }
            let buttonHeight = close.frame.height
            let height = WindowChrome.bandHeight
            var frame = container.frame
            if frame.height != height || frame.minY != window.frame.height - height {
                frame.size.height = height
                frame.origin.y = window.frame.height - height
                container.frame = frame
            }
            let spacing = Self.nativeButtonSpacing
            let y = height - WindowChrome.trafficLightOrigin.y - buttonHeight
            for (index, button) in [close, miniaturize, zoom].enumerated() {
                let origin = CGPoint(x: WindowChrome.trafficLightOrigin.x + CGFloat(index) * spacing, y: y)
                if button.frame.origin != origin { button.setFrameOrigin(origin) }
            }
        }
    }
}

/// Lets a transparent region of the 52pt band drag the window, as `-webkit-app-region: drag` does.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> DragView {
        DiagnosticActivity.shared.count("WindowDragArea.makeNSView")
        return DragView()
    }
    func updateNSView(_ view: DragView, context: Context) {
        DiagnosticActivity.shared.count("WindowDragArea.updateNSView")
    }

    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize": window?.performMiniaturize(nil)
                case "None": break
                default: window?.performZoom(nil)
                }
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

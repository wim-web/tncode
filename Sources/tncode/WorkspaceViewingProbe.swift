import AppKit
import SwiftUI

/// Reports whether the user can see the workspace window: tncode is the active app and the window is on screen, not
/// minimized or covered. T3 Code's visit tracker (`document-viewed`: visible and focused) counts a visit to the open
/// thread only then, so a turn that ends while the user is in another app stays Done in the sidebar until they return.
struct WorkspaceViewingProbe: NSViewRepresentable {
    let report: (Bool) -> Void

    func makeNSView(context: Context) -> Probe {
        DiagnosticActivity.shared.count("WorkspaceViewingProbe.makeNSView")
        return Probe(report: report)
    }

    func updateNSView(_ view: Probe, context: Context) {
        DiagnosticActivity.shared.count("WorkspaceViewingProbe.updateNSView")
        view.report = report
    }

    final class Probe: NSView {
        var report: (Bool) -> Void
        private var observers: [NSObjectProtocol] = []

        init(report: @escaping (Bool) -> Void) {
            self.report = report
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            DiagnosticActivity.shared.count("Probe.viewDidMoveToWindow")
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            let center = NotificationCenter.default
            let names: [(Notification.Name, AnyObject?)] = [
                (NSApplication.didBecomeActiveNotification, NSApp),
                (NSApplication.didResignActiveNotification, NSApp),
                (NSWindow.didMiniaturizeNotification, window),
                (NSWindow.didDeminiaturizeNotification, window),
                (NSWindow.didChangeOcclusionStateNotification, window),
            ]
            for (name, object) in names {
                observers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.update() }
                })
            }
            // After the update that attached the window, so the model isn't changed while SwiftUI draws.
            DispatchQueue.main.async { [weak self] in self?.update() }
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }

        private func update() {
            guard let window else { return }
            report(NSApp.isActive && window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible))
        }
    }
}

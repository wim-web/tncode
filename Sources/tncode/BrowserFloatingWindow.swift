import AppKit
import SwiftUI

struct BrowserFloatingWindow: NSViewRepresentable {
    let session: BrowserPreviewSession
    let dock: () -> Void
    let dismiss: () -> Void

    func makeNSView(context: Context) -> Anchor {
        DiagnosticActivity.shared.count("BrowserFloatingWindow.makeNSView")
        return Anchor(panel: BrowserFloatingPanel(session: session, dock: dock, dismiss: dismiss,
                                           keybindings: context.environment.keybindings))
    }

    func updateNSView(_ view: Anchor, context: Context) {
        DiagnosticActivity.shared.count("BrowserFloatingWindow.updateNSView")
        view.panel?.update(keybindings: context.environment.keybindings)
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        DiagnosticActivity.shared.count("BrowserFloatingWindow.dismantleNSView")
        view.panel?.detach()
        view.panel = nil
    }

    final class Anchor: NSView {
        var panel: BrowserFloatingPanel?

        init(panel: BrowserFloatingPanel) {
            self.panel = panel
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            DiagnosticActivity.shared.count("Anchor.viewDidMoveToWindow")
            super.viewDidMoveToWindow()
            guard let window else {
                panel?.detach()
                return
            }
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                self.panel?.present(relativeTo: window)
            }
        }
    }
}

/// The floating window's content, with the workspace's keybindings.
private struct BrowserFloatingRoot: View {
    let session: BrowserPreviewSession
    let dock: () -> Void
    let keybindings: KeybindingConfig

    var body: some View {
        let _ = DiagnosticActivity.shared.count("BrowserFloatingRoot.body")
        BrowserSessionView(session: session, location: .window(dock: dock))
            .t3PopupHost()
            .environment(\.keybindings, keybindings)
    }
}

final class BrowserFloatingPanel: NSPanel, NSWindowDelegate {
    private let dismissPreview: () -> Void
    private let host: NSHostingView<BrowserFloatingRoot>

    init(session: BrowserPreviewSession, dock: @escaping () -> Void, dismiss: @escaping () -> Void,
         keybindings: KeybindingConfig = .defaults) {
        dismissPreview = dismiss
        host = NSHostingView(rootView: BrowserFloatingRoot(session: session, dock: dock, keybindings: keybindings))
        super.init(contentRect: NSRect(x: 0, y: 0, width: 500, height: 360),
                   styleMask: [.titled, .closable, .resizable, .utilityWindow],
                   backing: .buffered, defer: true)
        title = String(localized: "Floating Browser Preview")
        setAccessibilityIdentifier("browser-floating-window")
        isFloatingPanel = true
        hidesOnDeactivate = true
        isReleasedWhenClosed = false
        contentMinSize = NSSize(width: 320, height: 200)
        delegate = self
        contentView = host
    }

    func update(keybindings: KeybindingConfig) {
        guard host.rootView.keybindings != keybindings else { return }
        let root = host.rootView
        host.rootView = BrowserFloatingRoot(session: root.session, dock: root.dock, keybindings: keybindings)
    }

    func present(relativeTo workspace: NSWindow) {
        guard parent !== workspace else { return }
        let workspaceFrame = workspace.frame
        setFrameTopLeftPoint(NSPoint(x: workspaceFrame.maxX - frame.width - 16, y: workspaceFrame.maxY - 68))
        workspace.addChildWindow(self, ordered: .above)
        orderFront(nil)
    }

    func detach() {
        parent?.removeChildWindow(self)
        orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        dismissPreview()
    }
}

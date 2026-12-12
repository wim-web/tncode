import AppKit
import SwiftUI
import WebKit

struct ChatVisualizationWebView: View {
    static let initialHeight: CGFloat = 320
    let html: String
    /// The app's colors and fonts as CSS variables, for a show_widget widget; nil keeps the system's.
    var theme: ChatWidgetTheme? = nil
    @State private var height = Self.initialHeight
    @State private var failed = false

    var body: some View {
        VisualizationPage(html: html, theme: theme, height: $height, failed: $failed)
            .frame(maxWidth: .infinity)
            .frame(height: failed ? 44 : height)
            .opacity(failed ? 0 : 1)
            .overlay {
                if failed { Text("Unable to load this HTML preview.").t3Font(size: 12).foregroundStyle(.secondary) }
            }
    }
}

private final class VisualizationWebView: WKWebView {
    private var forwardsScrollGesture: Bool?

    override func scrollWheel(with event: NSEvent) {
        let discrete = event.phase.isEmpty && event.momentumPhase.isEmpty
        if discrete || event.phase == .mayBegin || event.phase == .began {
            forwardsScrollGesture = nil
        }
        let forward = forwardsScrollGesture ?? shouldScrollTranscript(with: event)
        // Keep the first direction through diagonal movement and the trailing momentum events.
        if event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
            forwardsScrollGesture = forward
        }
        if forward, let scroll = enclosingScrollView {
            scroll.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    private func shouldScrollTranscript(with event: NSEvent) -> Bool {
        if let responder = window?.firstResponder as? NSView,
           responder === self || responder.isDescendant(of: self) { return false }
        return event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
            && abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
    }
}

private struct VisualizationPage: NSViewRepresentable {
    let html: String
    let theme: ChatWidgetTheme?
    @Binding var height: CGFloat
    @Binding var failed: Bool
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences.isElementFullscreenEnabled = false
        configuration.allowsAirPlayForMediaPlayback = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let controller = configuration.userContentController
        controller.add(context.coordinator, contentWorld: Coordinator.heightWorld, name: "height")
        controller.addUserScript(WKUserScript(
            source: Self.restrictInteraction, injectionTime: .atDocumentStart, forMainFrameOnly: false
        ))
        controller.addUserScript(WKUserScript(
            source: Self.observeHeight, injectionTime: .atDocumentEnd, forMainFrameOnly: false,
            in: Coordinator.heightWorld
        ))
        let webView = VisualizationWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.setAccessibilityIdentifier("chat-visualization")
        // A themed widget is transparent, so the conversation shows behind it as its rules promise.
        if theme != nil, webView.responds(to: NSSelectorFromString("_setDrawsBackground:"))
            || webView.responds(to: NSSelectorFromString("setDrawsBackground:")) {
            webView.setValue(false, forKey: "drawsBackground")
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        webView.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        context.coordinator.height = $height
        context.coordinator.failed = $failed
        context.coordinator.load(.init(html: html, theme: theme), in: webView)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.loadTask?.cancel()
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "height", contentWorld: Coordinator.heightWorld)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        static let heightWorld = WKContentWorld.world(name: "ChatVisualizationLayout")
        private static let resourceRules = Task {
            try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "chat-visualization-offline-v1", encodedContentRuleList: Coordinator.offlineRules
            )
        }

        var height: Binding<CGFloat>?
        var failed: Binding<Bool>?
        var loadTask: Task<Void, Never>?
        private var page: Page?
        private var hasResourceRules = false
        private var documentID: UUID?
        private var allowsShellLoad = false
        private var navigation: WKNavigation?

        struct Page: Equatable {
            let html: String
            let theme: ChatWidgetTheme?
        }

        func load(_ page: Page, in webView: WKWebView) {
            guard page != self.page else { return }
            self.page = page
            loadTask?.cancel()
            navigation = nil
            webView.stopLoading()
            documentID = nil
            loadTask = Task { [weak self, weak webView] in
                let rules = try? await Self.resourceRules.value
                guard !Task.isCancelled, let self, let webView else { return }
                failed?.wrappedValue = rules == nil
                guard let rules else { return }
                if !hasResourceRules {
                    webView.configuration.userContentController.add(rules)
                    hasResourceRules = true
                }
                let id = UUID()
                documentID = id
                allowsShellLoad = true
                navigation = webView.loadHTMLString(
                    VisualizationPage.document(page.html, id: id, theme: page.theme), baseURL: URL(string: "about:blank")
                )
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let target = action.targetFrame, action.navigationType == .other,
                  action.sourceFrame.isMainFrame else { return .cancel }
            let url = action.request.url?.absoluteString
            if !target.isMainFrame, url == "about:srcdoc" { return .allow }
            if target.isMainFrame, url == "about:blank", allowsShellLoad {
                allowsShellLoad = false
                return .allow
            }
            return .cancel
        }

        func webView(
            _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
            initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
        ) async -> WKPermissionDecision {
            .deny
        }

        func webView(
            _ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
            initiatedByFrame frame: WKFrameInfo
        ) async -> [URL]? {
            nil
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if let navigation, self.navigation === navigation { failed?.wrappedValue = true }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            if let navigation, self.navigation === navigation { failed?.wrappedValue = true }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            failed?.wrappedValue = true
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard !message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
                  body["id"] as? String == documentID?.uuidString,
                  let contentHeight = body["height"] as? Double, contentHeight.isFinite else { return }
            let nextHeight = CGFloat(min(720, max(44, contentHeight.rounded(.up))))
            if height?.wrappedValue != nextHeight { height?.wrappedValue = nextHeight }
        }

        private static let offlineRules = """
        [
          {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
          {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}},
          {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}}
        ]
        """
    }

    private static let systemFrameStyle = """
    :root { color-scheme: light dark; color: CanvasText; background: Canvas; }
        body { display: flow-root; margin: 0; font: 14px -apple-system, sans-serif; }
    """

    static func document(_ html: String, id: UUID, theme: ChatWidgetTheme? = nil) -> String {
        let policy = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'; frame-src"
        let frame = """
        <!doctype html>
        <html data-visualization-id="\(id.uuidString)">
        <head>
          <meta charset="utf-8">
          <meta http-equiv="Content-Security-Policy" content="\(policy) 'none'">
          <meta http-equiv="x-dns-prefetch-control" content="off">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <style>
            \(theme?.frameStyle ?? Self.systemFrameStyle)
            img, svg, canvas { max-width: 100%; }
            .viz-dotted-background {
              background-image: radial-gradient(circle, color-mix(in srgb, CanvasText 14%, transparent) .8px, transparent .8px);
              background-position: center;
              background-size: 16px 16px;
            }
          </style>
        </head>
        <body>\(html)</body>
        </html>
        """
        let srcdoc = frame.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
        return """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta http-equiv="Content-Security-Policy" content="\(policy) about:">
          <style>
            :root { color-scheme: \(theme?.colorScheme ?? "light dark"); background: \(theme == nil ? "Canvas" : "transparent"); }
            html, body { height: 100%; margin: 0; overflow: hidden; }
            iframe { display: block; width: 100%; height: 100%; border: 0; }
          </style>
        </head>
        <body>
          <iframe sandbox="allow-scripts allow-forms" referrerpolicy="no-referrer" srcdoc="\(srcdoc)"></iframe>
        </body>
        </html>
        """
    }

    private static let restrictInteraction = """
    (() => {
      for (const name of ["RTCPeerConnection", "webkitRTCPeerConnection", "WebTransport", "Notification"]) {
        Object.defineProperty(window, name, { value: undefined });
      }
      for (const name of ["geolocation", "clipboard"]) {
        Object.defineProperty(Navigator.prototype, name, { value: undefined });
      }
      for (const name of ["contextmenu", "dragover", "drop"]) {
        addEventListener(name, event => {
          event.preventDefault();
          event.stopImmediatePropagation();
        }, true);
      }
    })();
    """

    private static let observeHeight = """
    (() => {
      const id = document.documentElement.dataset.visualizationId;
      if (window === window.top || !id || !document.body) return;
      const body = document.body;
      let lastHeight;
      function reportHeight() {
        const height = Math.ceil(Math.max(body.getBoundingClientRect().height, body.scrollHeight));
        if (height === lastHeight) return;
        lastHeight = height;
        window.webkit.messageHandlers.height.postMessage({ id, height });
      }
      new ResizeObserver(reportHeight).observe(body);
      addEventListener("resize", reportHeight);
      addEventListener("load", reportHeight, true);
      reportHeight();
    })();
    """
}

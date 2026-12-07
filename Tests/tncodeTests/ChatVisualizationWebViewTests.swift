import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import tncode

@MainActor
final class ChatVisualizationWebViewTests: XCTestCase {
    func testSandboxedFormUpdatesInlinePreviewHeight() async throws {
        let html = """
        <form></form>
        <div style="height: 70px"></div>
        <script>
          const form = document.querySelector("form");
          form.addEventListener("submit", event => {
            event.preventDefault();
            document.querySelector("div").style.height = "185px";
          });
          form.requestSubmit();
        </script>
        """
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try html.write(to: root.appendingPathComponent("form.html"), atomically: true, encoding: .utf8)
        let reply = #"visualize{"path":"form.html","title":"フォーム"}"#
        let host = NSHostingView(rootView: ChatMarkdownView(text: reply)
            .environment(\.chatVisualizationDirectory, root.path))
        host.frame.size = NSSize(width: 500, height: 400)

        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if webView(in: host)?.frame.height == 185 { return }
            try await Task.sleep(for: .milliseconds(50))
        }

        XCTAssertEqual(webView(in: host)?.frame.height, 185)
    }

    private func webView(in view: NSView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        return view.subviews.lazy.compactMap { self.webView(in: $0) }.first
    }
}

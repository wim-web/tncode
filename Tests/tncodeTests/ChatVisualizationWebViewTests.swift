import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import tncode

@MainActor
final class ChatVisualizationWebViewTests: XCTestCase {
    func testUnfocusedPreviewForwardsVerticalWheelToTranscript() throws {
        let scroll = WheelRecordingScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        let host = NSHostingView(rootView: ChatVisualizationWebView(html: "<button>Preview</button>"))
        host.frame = NSRect(x: 0, y: 0, width: 500, height: 600)
        scroll.documentView = host
        host.layoutSubtreeIfNeeded()
        let preview = try XCTUnwrap(webView(in: host))
        let target = try XCTUnwrap(preview.hitTest(NSPoint(x: preview.frame.midX, y: preview.frame.midY)))

        func wheel(vertical: Int32, horizontal: Int32 = 0, flags: CGEventFlags = [],
                   phase: CGScrollPhase? = nil, momentum: CGMomentumScrollPhase = .none) throws -> NSEvent {
            let cgEvent = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                                wheel1: vertical, wheel2: horizontal, wheel3: 0))
            cgEvent.flags = flags
            if let phase { cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue)) }
            cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
            return try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        }

        let vertical = try wheel(vertical: -20, horizontal: 2)
        target.scrollWheel(with: vertical)
        target.scrollWheel(with: try wheel(vertical: 2, horizontal: 14))
        target.scrollWheel(with: try wheel(vertical: -14, flags: .maskAlternate))
        let gesture = try [
            wheel(vertical: -10, phase: .began), wheel(vertical: -2, horizontal: 3, phase: .changed),
            wheel(vertical: 0, phase: .ended), wheel(vertical: -1, horizontal: 2, momentum: .begin),
            wheel(vertical: 0, momentum: .end)
        ]
        for event in gesture { target.scrollWheel(with: event) }
        XCTAssertEqual(scroll.events, [vertical] + gesture)
    }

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

private final class WheelRecordingScrollView: NSScrollView {
    var events: [NSEvent] = []

    override func scrollWheel(with event: NSEvent) {
        events.append(event)
    }
}

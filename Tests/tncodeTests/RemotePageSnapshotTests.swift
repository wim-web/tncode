import AppKit
import WebKit
import XCTest
@testable import tncode

/// Draws the remote access page's screens offscreen at a phone's size, to compare with the Mac app's chat.
/// `npm --prefix Remote run preview` writes each screen as a still page; this renders every page it finds in
/// TNCODE_REMOTE_PREVIEW into TNCODE_DESIGN_SNAPSHOTS, dark and light.
@MainActor
final class RemotePageSnapshotTests: XCTestCase {
    func testRenderRemotePages() async throws {
        let snapshots = try DesignSnapshotSession.open()
        guard let source = ProcessInfo.processInfo.environment["TNCODE_REMOTE_PREVIEW"] else {
            throw XCTSkip("Set TNCODE_REMOTE_PREVIEW to the folder npm --prefix Remote run preview wrote.")
        }
        let folder = URL(fileURLWithPath: source, isDirectory: true)
        let pages = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "html" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(pages.isEmpty, "No pages in \(source).")
        let size = NSSize(width: 390, height: 760)
        for page in pages {
            for (scheme, name) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
                let window = snapshots.makeOffscreenWindow(size: size, styleMask: [.borderless],
                                                           appearance: NSAppearance(named: name))
                let view = WKWebView(frame: NSRect(origin: .zero, size: size))
                window.contentView = view
                let loaded = PageLoad()
                view.navigationDelegate = loaded
                // Each page carries its own styles, so it loads as text, with nothing to fetch.
                view.loadHTMLString(try String(contentsOf: page, encoding: .utf8), baseURL: nil)
                do {
                    try await loaded.wait()
                } catch {
                    return XCTFail("\(page.lastPathComponent) did not load: \(error)")
                }
                let configuration = WKSnapshotConfiguration()
                configuration.rect = NSRect(origin: .zero, size: size)
                let image: NSImage = try await withCheckedThrowingContinuation { continuation in
                    view.takeSnapshot(with: configuration) { image, error in
                        if let image { continuation.resume(returning: image) }
                        else { continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown)) }
                    }
                }
                let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                let file = "remote-\(page.deletingPathExtension().lastPathComponent)-\(scheme).png"
                try png.write(to: snapshots.directory.appendingPathComponent(file))
                window.contentView = nil
                window.close()
            }
        }
    }
}

@MainActor
private final class PageLoad: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func wait() async throws {
        if let result { return try result.get() }
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    private func finish(_ result: Result<Void, Error>) {
        self.result = result
        continuation?.resume(with: result)
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }
}

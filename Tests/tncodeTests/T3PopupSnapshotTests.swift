import AppKit
import SwiftUI
import XCTest
@testable import tncode

/// Renders T3 popups offscreen, open, for comparison with T3 Code's select and menu popups.
/// Set TNCODE_DESIGN_SNAPSHOTS to an output directory to write popups-dark.png and popups-light.png.
/// The window is never shown.
@MainActor
final class T3PopupSnapshotTests: XCTestCase {
    func testRenderPopups() throws {
        guard let output = ProcessInfo.processInfo.environment["TNCODE_DESIGN_SNAPSHOTS"] else {
            throw XCTSkip("Set TNCODE_DESIGN_SNAPSHOTS to render design snapshots.")
        }
        let directory = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSApplication.shared.setActivationPolicy(.prohibited)
        for scheme in [ColorScheme.dark, .light] {
            let size = NSSize(width: 1180, height: 460)
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)!
            let host = NSHostingView(rootView: PopupGallery()
                .environment(\.colorScheme, scheme)
                .frame(width: size.width, height: size.height))
            host.sizingOptions = []
            host.appearance = appearance
            let window = NSWindow(contentRect: NSRect(origin: .init(x: -10000, y: -10000), size: size),
                                  styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.appearance = appearance
            window.contentView = host
            for _ in 0..<6 {
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            }
            let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2,
                pixelsHigh: Int(size.height) * 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = size
            appearance.performAsCurrentDrawingAppearance { host.cacheDisplay(in: host.bounds, to: bitmap) }
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: directory.appending(path: "popups-\(scheme == .dark ? "dark" : "light").png"))
            window.close()
        }
    }
}

private struct PopupGallery: View {
    @State private var language = "ja"
    @State private var width = "comfortable"
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = T3Palette(colorScheme)
        HStack(alignment: .top, spacing: 40) {
            T3Select("Language", selection: $language,
                     options: [("system", "System default"), ("en", "English"), ("ja", "日本語")])
            trigger("Open select")
                .t3Popup(isPresented: .constant(true), placement: T3PopupPlacement(align: .end, matchesAnchorWidth: true)) {
                    T3Menu(items: [
                        .radio("System default", selected: false) {},
                        .radio("English", selected: false) {},
                        .radio("日本語", selected: true) {},
                    ], style: .select, highlighted: 1, dismiss: {})
                }
            trigger("Open menu")
                .t3Popup(isPresented: .constant(true), placement: T3PopupPlacement(align: .start)) {
                    T3Menu(items: [
                        .label("Effort"),
                        .radio("Low", selected: false) {},
                        .radio("Medium (default)", selected: true) {},
                        .separator,
                        .item("Later today", detail: "18:00") {},
                        .item("Copy link", icon: .lucide(.copy), shortcut: "⌘C") {},
                        .checkbox("All providers", checked: true) {},
                        .checkbox("Claude", checked: false) {},
                        .item("Read only", subtitle: "Read files without running commands or editing.",
                              icon: .lucide(.lock)) {},
                        .item("Unavailable", disabled: true) {},
                        .item("Delete", icon: .lucide(.trash2), destructive: true) {},
                    ], highlighted: 4, dismiss: {})
                }
            trigger("Open combobox")
                .t3Popup(isPresented: .constant(true), placement: T3PopupPlacement(align: .start)) {
                    T3Menu(items: [
                        .radio("All projects", selected: false, check: true) {},
                        .radio("tncode", verbatim: true, icon: .lucide(.folder), selected: true, check: true) {},
                        .radio("t3code", verbatim: true, icon: .lucide(.folder), selected: false, check: true) {},
                    ], style: .combobox, width: 240, searchPrompt: "Search projects", highlighted: 2, dismiss: {})
                }
            trigger("Open calendar")
                .t3Popup(isPresented: .constant(true), placement: T3PopupPlacement(align: .start)) {
                    T3Calendar(selection: Date(timeIntervalSince1970: 1_796_000_000),
                               minimum: Date(timeIntervalSince1970: 1_795_600_000),
                               today: Date(timeIntervalSince1970: 1_795_800_000)) { _ in }
                        .padding(8)
                        .t3PopupSurface(radius: 12)
                }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.canvas)
        .t3PopupHost()
    }

    private func trigger(_ title: String) -> some View {
        Text(title).font(.system(size: 14)).modifier(T3FieldChrome()).frame(width: 160, alignment: .leading)
    }
}

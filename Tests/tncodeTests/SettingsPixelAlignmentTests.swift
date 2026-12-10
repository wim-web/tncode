import AppKit
import SwiftUI
import XCTest
@testable import tncode

/// Opening Settings leaves its scroll views and its focused field on whole pixels. The card scales in, and a
/// scroll view left a fraction of a point off by that scale draws every line of its text blurred on a 1x display.
///
/// Laid out in an offscreen window that is never shown; set TNCODE_DESIGN_SNAPSHOTS to run it.
@MainActor
final class SettingsPixelAlignmentTests: XCTestCase {
    func testOpeningSettingsLeavesScrollViewsAndTheFocusedFieldOnWholePixels() throws {
        let session = try DesignSnapshotSession.open()
        let root = FileManager.default.temporaryDirectory.appending(path: "settings-alignment-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "projects/project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let thread = Conversation(id: UUID(), title: "Thread", lastActiveAt: Date(), shelf: nil, isDraft: false)
        let project = Project(id: UUID(), path: folder.path, title: "project", conversations: [thread],
                              selectedConversation: thread.id, createdAt: Date())
        do {
            let store = try WorkspaceStore(root: root)
            try store.save(Workspace(projects: [project], selectedProject: project.id,
                                     model: ModelSettings(model: "claude-opus-4-5", thinkingLevel: .low),
                                     welcomeCompleted: true))
            try FileManager.default.createDirectory(at: store.history(project: project.id, conversation: thread.id),
                                                    withIntermediateDirectories: true)
        }
        let model = WorkspaceModel(root: root, keychainService: "settings-alignment-\(UUID().uuidString)",
                                   credentialExists: { _ in true }, readCredential: { _ in "fixture" },
                                   makeProcess: { _, _ in SettingsAlignmentConnection() }, makeGhq: { nil })
        defer { model.terminate() }
        model.start()
        XCTAssertNil(model.startupFailure)

        let suite = "SettingsPixelAlignment.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let pasteboard = NSPasteboard(name: .init("dev.tncode.settings-alignment.\(UUID().uuidString)"))
        let settings = AppearanceSettings(defaults: defaults)

        var focusedOpenings = 0
        // Odd and even sides, and a window wide enough that the card stops growing and sits centred.
        for size in [NSSize(width: 1146, height: 1409), NSSize(width: 1146, height: 1408),
                     NSSize(width: 1441, height: 1409)] {
            let product = Color.black
                .modifier(SettingsPresentation(model: model, appearance: settings, browserDefaults: defaults,
                                               pasteboard: pasteboard, openWelcome: {}))
                .defaultAppStorage(defaults)
                .environment(\.colorScheme, .dark)
                .environment(\.t3Themes, settings.themes)
                .t3Typography(settings.typography)
                .ignoresSafeArea()
            let host = NSHostingView(rootView: product)
            host.sizingOptions = []
            host.appearance = appearance
            let window = session.makeOffscreenWindow(
                size: size, styleMask: [.titled, .closable, .miniaturizable, .resizable], appearance: appearance)
            window.contentView = host
            window.styleMask.insert(.fullSizeContentView)
            window.setFrame(NSRect(origin: .init(x: -10000, y: -10000), size: size), display: false)
            defer { window.close() }

            for round in 1...2 {
                model.settingsRequest = nil
                Self.settle(host, for: 0.3)
                model.openSettings(.general)
                // Past the 0.15s the card takes to appear.
                Self.settle(host, for: 0.6)

                let scrolls = Self.scrollViews(in: host)
                XCTAssertGreaterThanOrEqual(scrolls.count, 2,
                                            "Settings shows its navigation and its page in scroll views.")
                let opening = "\(Int(size.width))×\(Int(size.height)), opening \(round)"
                for scroll in scrolls {
                    let origin = scroll.contentView.bounds.origin
                    XCTAssertEqual(origin, CGPoint(x: origin.x.rounded(), y: origin.y.rounded()),
                                   "\(opening): a scroll view \(Int(scroll.frame.width)) wide rests at a "
                                       + "fraction of a point.")
                }
                // Settings opens with its search field focused; the field's editor sits on whole pixels too.
                // Only the first offscreen window takes the focus.
                if let editor = window.firstResponder as? NSTextView {
                    focusedOpenings += 1
                    let pixels = window.backingScaleFactor
                    for view in [editor, editor.superview].compactMap({ $0 }) {
                        for value in [view.frame.minX, view.frame.minY, view.frame.width, view.frame.height] {
                            XCTAssertEqual(value * pixels, (value * pixels).rounded(), accuracy: 0.000_1,
                                           "\(opening): the search field's \(type(of: view)) is at \(view.frame).")
                        }
                    }
                }
            }
            model.settingsRequest = nil
            Self.settle(host, for: 0.3)
        }
        XCTAssertGreaterThan(focusedOpenings, 0, "No opening focused the search field, so no field editor was checked.")
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
    }

    private static func settle(_ host: NSView, for seconds: TimeInterval) {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end {
            host.layoutSubtreeIfNeeded()
            CATransaction.flush()
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        }
    }
}

@MainActor private final class SettingsAlignmentConnection: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?

    func send(_ command: any Encodable) throws {
        if command is OpenConversation {
            DispatchQueue.main.async { [weak self] in self?.onEvent?(.ready([], supportsImages: false)) }
        }
    }

    func close() {
        onEvent = nil
        onClose = nil
    }
}

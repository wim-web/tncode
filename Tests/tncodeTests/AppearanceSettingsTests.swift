import AppKit
import SwiftUI
import XCTest
@testable import tncode

@MainActor
final class AppearanceSettingsTests: XCTestCase {
    func testChoicesReloadIndependentlyOfOtherPreferenceDomains() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let otherSuite = suite + ".other"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let otherDefaults = try XCTUnwrap(UserDefaults(suiteName: otherSuite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            otherDefaults.removePersistentDomain(forName: otherSuite)
        }

        let settings = AppearanceSettings(defaults: defaults)
        XCTAssertEqual(settings.colorScheme, .system)
        XCTAssertEqual(settings.chatWidth, .comfortable)

        let otherSettings = AppearanceSettings(defaults: otherDefaults)
        otherSettings.colorScheme = .light
        otherSettings.chatWidth = .wide

        for (scheme, width) in [(AppColorScheme.dark, ChatWidth.full), (.light, .wide), (.system, .comfortable)] {
            settings.colorScheme = scheme
            settings.chatWidth = width
            let reloaded = AppearanceSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
            XCTAssertEqual(reloaded.colorScheme, scheme)
            XCTAssertEqual(reloaded.chatWidth, width)
        }

        settings.colorScheme = .dark
        settings.chatWidth = .full
        settings.restoreDefaults()
        let restored = AppearanceSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(restored.colorScheme, .system)
        XCTAssertEqual(restored.chatWidth, .comfortable)
        let otherReloaded = AppearanceSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: otherSuite)))
        XCTAssertEqual(otherReloaded.colorScheme, .light)
        XCTAssertEqual(otherReloaded.chatWidth, .wide)
    }

    func testInvalidPreferencesFallBackIndependently() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.setPersistentDomain([
            "appearance.colorScheme": "invalid",
            "appearance.chatWidth": "full",
        ], forName: suite)
        var settings = AppearanceSettings(defaults: defaults)
        XCTAssertEqual(settings.colorScheme, .system)
        XCTAssertEqual(settings.chatWidth, .full)

        defaults.setPersistentDomain([
            "appearance.colorScheme": "dark",
            "appearance.chatWidth": 123,
        ], forName: suite)
        settings = AppearanceSettings(defaults: defaults)
        XCTAssertEqual(settings.colorScheme, .dark)
        XCTAssertEqual(settings.chatWidth, .comfortable)
    }

    func testChangedSettingNamesTracksEveryRestorableAppearancePreference() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppearanceSettings(defaults: defaults, stage: .dev)
        XCTAssertTrue(settings.changedSettingNames.isEmpty)

        let mutations: [(String, (AppearanceSettings) -> Void)] = [
            ("colorScheme", { $0.colorScheme = .dark }),
            ("chatWidth", { $0.chatWidth = .wide }),
            ("lightTheme", { $0.lightTheme = .ocean }),
            ("darkTheme", { $0.darkTheme = .grove }),
            ("environmentIdentification", { $0.environmentIdentification = .pill }),
            ("interface font family", { $0.typography.sans = "Helvetica" }),
            ("interface font size", { $0.typography.interfaceSize = 18 }),
            ("prompt font family", { $0.typography.composer = "Menlo" }),
            ("prompt font size", { $0.typography.promptSize = 16 }),
            ("code font family", { $0.typography.code = "Menlo" }),
            ("code font size", { $0.typography.codeSize = 15 }),
            ("terminal font family", { $0.typography.terminal = "Menlo" }),
            ("terminal font size", { $0.typography.terminalSize = 14 }),
        ]
        for (label, mutate) in mutations {
            mutate(settings)
            XCTAssertFalse(settings.changedSettingNames.isEmpty, "Changing \(label) must appear in changedSettingNames.")
            settings.restoreDefaults()
            XCTAssertTrue(settings.changedSettingNames.isEmpty, "restoreDefaults must clear \(label).")
            XCTAssertEqual(settings.environmentIdentification, .defaultValue)
        }
    }

    func testTypographyPersistsAndRestoresWithoutSeparateFonts() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppearanceSettings(defaults: defaults)
        XCTAssertEqual(settings.typography, T3Typography())
        let chosen = T3Typography(sans: "Helvetica", composer: "Courier New", code: "Menlo", terminal: "Courier New",
                                  interfaceSize: 18, promptSize: 15, codeSize: 12, terminalSize: 10, separate: true)
        settings.typography = chosen
        XCTAssertEqual(AppearanceSettings(defaults: defaults).typography, chosen)
        XCTAssertEqual(settings.changedSettingNames.filter { $0.localizedCaseInsensitiveContains("font") }.count, 4,
                       "Each font row reports one changed setting: \(settings.changedSettingNames)")

        // Restore device defaults puts back the fonts; "Separate fonts" is a local view preference, as in T3 Code.
        settings.restoreDefaults()
        var expected = T3Typography()
        expected.separate = true
        XCTAssertEqual(settings.typography, expected)
        XCTAssertEqual(AppearanceSettings(defaults: defaults).typography, expected)
        XCTAssertTrue(settings.changedSettingNames.isEmpty)
    }

    func testOutOfRangeFontSizesFallBackToTheirDefaults() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.setPersistentDomain([
            "appearance.fontSizeInterface": 11,
            "appearance.fontSizePrompt": 21,
            "appearance.fontSizeCode": "big",
            "appearance.fontSizeTerminal": 8,
            "appearance.fontFamilyCode": "Menlo",
        ], forName: suite)
        let typography = AppearanceSettings(defaults: defaults).typography
        XCTAssertEqual(typography.interfaceSize, T3Typography.defaultInterfaceSize)
        XCTAssertEqual(typography.promptSize, T3Typography.defaultPromptSize)
        XCTAssertEqual(typography.codeSize, T3Typography.defaultCodeSize)
        XCTAssertEqual(typography.terminalSize, 8)
        XCTAssertEqual(typography.code, "Menlo")
    }

    func testFontSmoothingWritesTheAppsFontSmoothingPreference() throws {
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppearanceSettings(defaults: defaults)
        XCTAssertTrue(settings.fontSmoothing, "T3 Code smooths fonts thin by default.")
        XCTAssertEqual(defaults.object(forKey: FontSmoothing.preferenceKey) as? Int, 0)

        settings.fontSmoothing = false
        XCTAssertNil(defaults.object(forKey: FontSmoothing.preferenceKey), "Off leaves the system's setting in charge.")
        let reloaded = AppearanceSettings(defaults: defaults)
        XCTAssertFalse(reloaded.fontSmoothing)
        XCTAssertNil(defaults.object(forKey: FontSmoothing.preferenceKey))

        reloaded.fontSmoothing = true
        XCTAssertEqual(defaults.object(forKey: FontSmoothing.preferenceKey) as? Int, 0)
    }

    func testWorkspaceDeviceDefaultsReportAndResetTheSameFields() {
        var clean = Workspace(selectedProject: UUID(), worktreesDirectory: "/fixture/worktrees")
        XCTAssertTrue(clean.changedDeviceSettingNames.isEmpty)
        XCTAssertFalse(clean.resetDeviceDefaults())

        let mutations: [(String, (inout Workspace) -> Void)] = [
            ("snoozeOptions", { $0.snoozeOptions = Array(ThreadSnoozeSchedule.defaultOptions.prefix(1)) }),
            ("defaultThreadEnvMode", { $0.defaultThreadEnvMode = .worktree }),
            ("newWorktreesStartFromRemote", { $0.newWorktreesStartFromRemote = false }),
            ("addProjectBaseDirectory", { $0.addProjectBaseDirectory = "/fixture/projects" }),
            ("responseStreamingMode", { $0.responseStreamingMode = .turn }),
            ("threadTitles", { $0.threadTitles = .init(enabled: true) }),
            ("threadTitleInterval", { $0.threadTitles = .init(interval: 2) }),
            ("threadTitleModel", { $0.threadTitles = .init(model: .chatGPT) }),
            ("confirmThreadArchive", { $0.confirmThreadArchive = true }),
            ("watchNewLinks", { $0.threadPullRequestPreferences = .init(watchNewLinksEnabled: true) }),
            ("watchReactions", { $0.threadPullRequestPreferences = .init(watchReactions: ["feedback": .report]) }),
            ("proactivePanels", { $0.threadPullRequestPreferences = .init(proactivePanels: true) }),
            ("settleOnMerge", { $0.threadPullRequestPreferences = .init(settleOnMerge: false) }),
            ("inactivityDays", { $0.threadPullRequestPreferences = .init(inactivityDays: 7) }),
            ("keepPullRequests", { $0.threadPullRequestPreferences = .init(keepPullRequests: true) }),
            ("toolsWithoutApproval", { $0.toolsWithoutApproval = [AppToolApproval.createPullRequest.rawValue] }),
        ]
        for (label, mutate) in mutations {
            var workspace = clean
            mutate(&workspace)
            XCTAssertFalse(workspace.changedDeviceSettingNames.isEmpty, "Changing \(label) must report a changed device setting.")
            XCTAssertTrue(workspace.resetDeviceDefaults(), "resetDeviceDefaults must reset \(label).")
            XCTAssertTrue(workspace.changedDeviceSettingNames.isEmpty, "resetDeviceDefaults must clear \(label).")
            XCTAssertEqual(workspace.worktreesDirectory, clean.worktreesDirectory)
            XCTAssertEqual(workspace.selectedProject, clean.selectedProject)
        }
    }

    func testLegacyPullRequestPreferencesLeaveAutomaticWatchOff() throws {
        let data = Data(#"{"proactivePanels":true,"settleOnMerge":false,"keepPullRequests":true}"#.utf8)
        let preferences = try JSONDecoder().decode(ThreadPullRequestPreferences.self, from: data)

        XCTAssertFalse(preferences.watchNewLinks)
        XCTAssertTrue(preferences.proactivePanels)
        XCTAssertFalse(preferences.settleOnMerge)
        XCTAssertTrue(preferences.keepPullRequests)
    }

    func testNativeWindowAndSwiftUIHostingInheritAppAppearance() async throws {
        try requireTestDesktop()
        let app = NSApplication.shared
        let original = app.appearance
        defer { app.appearance = original }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let probe = SchemeProbe()
        let host = NSHostingView(rootView: SchemeProbeView(probe: probe))
        window.contentView = host

        let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]
        for scheme in [AppColorScheme.light, .dark, .system] {
            scheme.apply(to: app)
            let native = switch scheme {
            case .system: app.effectiveAppearance.bestMatch(from: appearances)
            case .light: NSAppearance.Name.aqua
            case .dark: NSAppearance.Name.darkAqua
            }
            let swiftUI: ColorScheme = native == .darkAqua ? .dark : .light
            for _ in 0..<20 where probe.scheme != swiftUI {
                host.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(window.effectiveAppearance.bestMatch(from: appearances), native)
            XCTAssertEqual(probe.scheme, swiftUI)
        }

        XCTAssertNil(app.appearance)
        XCTAssertNil(window.appearance)
    }

    func testWidthChangesResizeHostedComposerAndTranscript() async throws {
        try requireTestDesktop()
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let draft = Conversation(id: UUID(), title: "Draft", isDraft: true, composerText: "Keep typing")
        let submitted = Conversation(id: UUID(), title: "Submitted", isDraft: false)
        let project = Project(id: UUID(), path: root.path, title: "Fixture",
                              conversations: [draft], selectedConversation: draft.id)
        let scratch: Project
        do {
            let store = try WorkspaceStore(root: root)
            scratch = try store.makeScratchProject(for: submitted)
            try store.save(Workspace(projects: [project, scratch], selectedProject: project.id, welcomeCompleted: true))
        }
        let model = WorkspaceModel(root: root, keychainService: UUID().uuidString, makeProcess: { _, _ in
            throw WorkspaceError("No Pi helper in this test.")
        })
        defer { model.terminate() }
        let suite = "AppearanceSettingsTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppearanceSettings(defaults: defaults)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1680, height: 720),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: HostedWorkspace(model: model, settings: settings)
            .defaultAppStorage(defaults))
        window.contentView = host

        let composer = { self.findSubview(in: host) { (field: NSTextField) in
            field.placeholderString == "Ask anything..."
        } }
        let transcript = { self.findSubview(in: host) { (view: NSScrollView) in
            view.bounds.width > 256
        } }
        try await assertWidth(710, in: host) { composer()?.superview }
        let draftComposer = try XCTUnwrap(composer())
        XCTAssertTrue(window.makeFirstResponder(draftComposer))
        let editor = try XCTUnwrap(draftComposer.currentEditor() as? NSTextView)
        let caret = NSRange(location: 4, length: 0)
        editor.setSelectedRange(caret)
        let draftFrames: [(viewport: CGFloat, x: CGFloat, width: CGFloat)] = [
            (1080, 318, 701), (900, 318, 521), (1440, 493.5, 710), (1080, 318, 701),
        ]
        for sample in draftFrames {
            window.setContentSize(NSSize(width: sample.viewport, height: 720))
            try await assertWidth(sample.width, in: host, view: composer)
            let frame = host.convert(draftComposer.bounds, from: draftComposer)
            XCTAssertEqual(frame.minX, sample.x, accuracy: 0.5)
            XCTAssertEqual(host.isFlipped ? frame.minY : host.bounds.height - frame.maxY, 317.3, accuracy: 0.5)
            XCTAssertEqual(frame.height, 53.5, accuracy: 0.5)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(editor.selectedRange(), caret)
        }
        window.setContentSize(NSSize(width: 1680, height: 720))
        for (mode, width) in [(ChatWidth.comfortable, 710.0), (.wide, 1126.0), (.full, 1301.0)] {
            settings.chatWidth = mode
            try await assertWidth(width, in: host) { composer()?.superview }
            XCTAssertTrue(composer() === draftComposer)
            XCTAssertTrue(window.firstResponder === editor)
            XCTAssertEqual(model.conversation?.id, draft.id)
            XCTAssertEqual(model.draft, "Keep typing")
        }
        model.selectConversation(submitted.id, in: scratch.id)
        XCTAssertEqual(model.conversation?.id, submitted.id)
        for (mode, width) in [(ChatWidth.full, 1301.0), (.wide, 1126.0), (.comfortable, 710.0)] {
            settings.chatWidth = mode
            try await assertWidth(width, in: host) { composer()?.superview }
            // Like T3 Code, the timeline scrolls across the whole chat column, outside the sidebar and its edge.
            try await assertWidth(1680 - WorkspaceLayout.defaultSidebarWidth - WorkspaceLayout.dividerWidth,
                                  in: host, view: transcript)
        }
    }

    private func assertWidth(_ width: CGFloat, in host: NSView, view: () -> NSView?) async throws {
        for _ in 0..<20 {
            host.layoutSubtreeIfNeeded()
            if let view = view(), abs(view.bounds.width - width) < 0.5 { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(try XCTUnwrap(view()).bounds.width, width, accuracy: 0.5)
    }

    private func findSubview<Subview: NSView>(in root: NSView, matching predicate: (Subview) -> Bool) -> Subview? {
        if let match = root as? Subview, predicate(match) { return match }
        for child in root.subviews {
            if let match = findSubview(in: child, matching: predicate) { return match }
        }
        return nil
    }
}

private struct HostedWorkspace: View {
    let model: WorkspaceModel
    @ObservedObject var settings: AppearanceSettings

    var body: some View {
        WorkspaceView(model: model, chatWidthMode: settings.chatWidth)
    }
}

private final class SchemeProbe {
    var scheme: ColorScheme?
}

private struct SchemeProbeView: NSViewRepresentable {
    let probe: SchemeProbe
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        probe.scheme = scheme
    }
}

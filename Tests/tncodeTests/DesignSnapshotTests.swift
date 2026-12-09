import AppKit
import SwiftUI
import XCTest
@testable import tncode

/// Renders the workspace offscreen for design comparison with T3 Code (1080×720, as in reference/screens captures).
/// Set TNCODE_DESIGN_SNAPSHOTS to an output directory to write PNGs, and optionally
/// TNCODE_DESIGN_STATES to a comma-separated list of empty, draft, thread, collapsed, sidebar, sidebar-folders,
/// sidebar-folders-multiline, scheduled-tasks, scheduled-task (the Scheduled tasks page's list and one task's page,
/// over the grouped two-line sidebar), settings-<page> (for example settings-general, or settings-appearance#word-wrap
/// to scroll to a row) or add-project, add-project-search and
/// add-project-url (Add project over a draft with fixture ghq repositories). The sidebar states show every row
/// status: working, approval, done, failed, woke, unsent, pinned and snoozed, as cards or inside project folders
/// on one or two lines. The window is never shown.
@MainActor
final class DesignSnapshotTests: XCTestCase {
    /// TNCODE_DESIGN_WIDTH and TNCODE_DESIGN_HEIGHT change the window size, for example to see a whole settings page.
    private static var size: NSSize {
        let environment = ProcessInfo.processInfo.environment
        return NSSize(width: environment["TNCODE_DESIGN_WIDTH"].flatMap(Double.init) ?? 1080,
                      height: environment["TNCODE_DESIGN_HEIGHT"].flatMap(Double.init) ?? 720)
    }

    func testRenderDesignSnapshots() throws {
        let snapshots = try DesignSnapshotSession.open()
        // TNCODE_DESIGN_LOCALE=ja renders with Localization/ja.lproj, as the packaged app does.
        if let locale = ProcessInfo.processInfo.environment["TNCODE_DESIGN_LOCALE"] {
            let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent()
            let path = package.appending(path: "Localization/\(locale).lproj").path
            let bundle = try XCTUnwrap(Bundle(path: path), "Missing \(path)")
            DesignLocalizedBundle.override = bundle
            DesignLocalizedBundle.installOverrides()
            object_setClass(Bundle.main, DesignLocalizedBundle.self)
        }
        for scheme in [ColorScheme.dark, .light] {
            for state in (ProcessInfo.processInfo.environment["TNCODE_DESIGN_STATES"]?.split(separator: ",").map(String.init) ?? ["empty", "draft", "thread"]) {
                try render(state: state, scheme: scheme, in: snapshots)
            }
        }
    }

    private func render(state name: String, scheme: ColorScheme, in snapshots: DesignSnapshotSession) throws {
        // "thread@ocean" renders the state with a built-in theme in both modes.
        let parts = name.split(separator: "@").map(String.init)
        let theme = parts.count > 1 ? T3ThemeID(rawValue: parts[1]) ?? .t3Code : .t3Code
        // "settings-appearance#interface-font" scrolls the settings page to that row.
        let anchorParts = parts[0].split(separator: "#", maxSplits: 1).map(String.init)
        let baseName = anchorParts[0]
        let settingsAnchor = anchorParts.count > 1 ? SettingsAnchor(rawValue: anchorParts[1]) : nil
        let settingsPage = baseName.hasPrefix("settings-") ? SettingsPage(rawValue: String(baseName.dropFirst("settings-".count))) : nil
        if baseName.hasPrefix("settings-"), settingsPage == nil { throw XCTSkip("Unknown settings page in \(name).") }
        // "scheduled-tasks" is the Scheduled tasks page's list and "scheduled-task" one task's page.
        let scheduledTasks = baseName.hasPrefix("scheduled-task")
        let sidebarStates = baseName.hasPrefix("sidebar")
        // "collapsed" is the thread state with the main sidebar hidden by its toggle (⌘B).
        let collapsed = baseName == "collapsed"
        let addProjectQuery: String? = switch baseName {
        case "add-project": ""
        case "add-project-search": "smbk"
        case "add-project-url": "https://github.com/wim-web/newtool"
        default: nil
        }
        let state = addProjectQuery != nil ? "draft"
            : settingsPage == nil && !sidebarStates && !collapsed && !scheduledTasks ? baseName : "thread"
        let root = FileManager.default.temporaryDirectory.appending(path: "design-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = ["tncode", "t3code", "dotfiles"].map { name in
            root.appending(path: "projects/\(name)", directoryHint: .isDirectory)
        }
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let ghq = addProjectQuery == nil ? nil : try FakeGhq(in: root, source: nil)
        if let ghq {
            for path in ["github.com/wim-web/ai-sandbox", "github.com/wim-web/ai-ultra-research", "github.com/wim-web/ari",
                         "github.com/wim-web/tncode", "bitbucket.org/linough/smart-booking",
                         "bitbucket.org/linough/smart-booking-api", "bitbucket.org/linough/smartbukkaku"] {
                try FileManager.default.createDirectory(at: ghq.folder(path).appending(path: ".git"),
                                                        withIntermediateDirectories: true)
            }
        }
        let now = Date()
        let draft = Conversation(id: UUID(), title: "New thread", isDraft: true, composerText: "")
        let active = Conversation(id: UUID(), title: "Match the sidebar design with T3 Code", lastActiveAt: now.addingTimeInterval(-120))
        let older = Conversation(id: UUID(), title: "Fix worktree retry after relaunch", lastActiveAt: now.addingTimeInterval(-7200))
        let oldest = Conversation(id: UUID(), title: "Investigate flaky terminal test", lastActiveAt: now.addingTimeInterval(-86400 * 3))
        let selected = state == "thread" ? active : draft
        let working = Conversation(id: UUID(), title: "Port the status pills", lastActiveAt: now.addingTimeInterval(-60))
        let approval = Conversation(id: UUID(), title: "Delete stale worktrees", lastActiveAt: now.addingTimeInterval(-300))
        let done = Conversation(id: UUID(), title: "Summarize the release notes", lastActiveAt: now.addingTimeInterval(-900))
        let failed = Conversation(id: UUID(), title: "Run the migration", lastActiveAt: now.addingTimeInterval(-1800))
        let woke = Conversation(id: UUID(), title: "Check the nightly build", lastActiveAt: now.addingTimeInterval(-3600 * 3),
                                snoozedUntil: now.addingTimeInterval(-600))
        let unsent = Conversation(id: UUID(), title: "Tidy the README", lastActiveAt: now.addingTimeInterval(-3600 * 4),
                                  composerText: "Also drop the old badges")
        let pinned = Conversation(id: UUID(), title: "Plan the 0.2 release", lastActiveAt: now.addingTimeInterval(-86400),
                                  shelf: .pinned)
        let snoozed = Conversation(id: UUID(), title: "Follow up on the review", lastActiveAt: now.addingTimeInterval(-86400 * 2),
                                   snoozedUntil: now.addingTimeInterval(3600 * 3))
        let turns = [working, approval, done, failed]
        let first = Project(id: UUID(), path: folders[0].path, title: "tncode",
                            conversations: sidebarStates ? [active, pinned] + turns + [woke, unsent, snoozed, older]
                                : state == "thread" ? [active, older, oldest] : [draft, active, older, oldest],
                            selectedConversation: selected.id, createdAt: now.addingTimeInterval(-86400 * 10))
        let second = Project(id: UUID(), path: folders[1].path, title: "t3code",
                             conversations: [Conversation(id: UUID(), title: "Review the PR panel layout", lastActiveAt: now.addingTimeInterval(-3600 * 5)),
                                             Conversation(id: UUID(), title: "Add keyboard shortcuts doc", lastActiveAt: now.addingTimeInterval(-86400 * 2))],
                             createdAt: now.addingTimeInterval(-86400 * 20))
        let third = Project(id: UUID(), path: folders[2].path, title: "dotfiles",
                            conversations: [Conversation(id: UUID(), title: "Update fish config", lastActiveAt: now.addingTimeInterval(-86400 * 8))],
                            createdAt: now.addingTimeInterval(-86400 * 30))
        var workspace = Workspace(projects: state == "empty" ? [] : [first, second, third],
                                  selectedProject: state == "empty" ? nil : first.id,
                                  model: ModelSettings(model: "claude-opus-4-5", thinkingLevel: .low),
                                  welcomeCompleted: true)
        if sidebarStates { workspace.snoozedShelfExpanded = true }
        if scheduledTasks {
            var morning = AutomationTask(projectID: first.id, title: "Check open pull requests",
                                         prompt: "List the open pull requests and summarize the ones that wait for review or have a failing check.",
                                         trigger: .fixedTime(hour: 9, minute: 0, weekdays: Set(1...5), timeZone: "Asia/Tokyo"),
                                         threadMode: .continue, threadID: older.id)
            morning.nextRunAt = now.addingTimeInterval(3600 * 14)
            morning.lastRunStatus = .succeeded
            morning.modelSelection = ModelSettings(model: "claude-opus-4-5", thinkingLevel: .high)
            morning.runs = [
                .init(id: UUID(), threadID: older.id, startedAt: now.addingTimeInterval(-3600 * 10), status: .succeeded),
                .init(id: UUID(), threadID: older.id, startedAt: now.addingTimeInterval(-3600 * 34), status: .succeeded),
                .init(id: UUID(), threadID: older.id, startedAt: now.addingTimeInterval(-3600 * 58), status: .failed,
                      failure: "The scheduled turn stopped before it finished."),
            ]
            var watch = AutomationTask(projectID: first.id, title: "Watch CI on main",
                                       prompt: "Check the latest CI run on main and report why it failed.",
                                       trigger: .interval(seconds: 1800))
            watch.nextRunAt = now.addingTimeInterval(60 * 12)
            watch.lastRunStatus = .running
            var updates = AutomationTask(projectID: second.id, title: "Review dependency updates",
                                         prompt: "List the dependencies that can be updated.",
                                         trigger: .fixedTime(hour: 10, minute: 0, weekdays: [1], timeZone: "Asia/Tokyo"))
            updates.nextRunAt = now.addingTimeInterval(86400 * 5)
            updates.lastRunStatus = .failed
            var paused = AutomationTask(projectID: first.id, title: "Find untranslated strings",
                                        prompt: "Look for keys without a Japanese translation.",
                                        trigger: .fixedTime(hour: 17, minute: 0, weekdays: [5], timeZone: "Asia/Tokyo"),
                                        enabled: false)
            paused.nextRunAt = now.addingTimeInterval(86400 * 2)
            workspace.automationTasks = [morning, watch, updates, paused]
        }
        if let ghq {
            // A registered ghq checkout shows as Added.
            let added = ghq.folder("bitbucket.org/linough/smartbukkaku").resolvingSymlinksInPath()
            workspace.projects.append(Project(id: UUID(), path: added.path, title: "smartbukkaku"))
        }
        do {
            let store = try WorkspaceStore(root: root)
            try store.save(workspace)
        }
        let messages: [ChatMessage] = state == "thread" ? [
            ChatMessage(id: "u1", role: .user, text: "The sidebar rows look different from T3 Code. Can you compare the padding and fonts?"),
            ChatMessage(id: "a1", role: .assistant, text: """
            I compared the two sidebars. T3 Code uses **13px** text for thread titles with a `0.625rem` row inset.

            1. Thread rows are 28px tall.
            2. Project headers use the folder icon.

            ```swift
            Text(title).font(.system(size: 13))
            ```

            The selected row uses a subtle accent background.
            """),
            ChatMessage(id: "u2", role: .user, text: "Great, apply it."),
            ChatMessage(id: "a2", role: .assistant, text: "Done. The rows now match."),
        ] : []
        var connections: [SnapshotConnection] = []
        let model = WorkspaceModel(root: root, keychainService: "design-\(UUID().uuidString)",
                                   credentialExists: sidebarStates ? { _ in true } : nil,
                                   readCredential: { _ in "fixture" }, makeProcess: { _, _ in
            let connection = SnapshotConnection(messages: messages)
            connections.append(connection)
            return connection
        }, makeGhq: { ghq?.client })
        defer { model.terminate() }
        model.start()
        if state == "thread" { model.selectConversation(active.id, in: first.id) }
        if sidebarStates {
            // Start a turn in each thread and leave it, so it carries on in the background.
            var started: [(connection: SnapshotConnection, prompt: SendPrompt)] = []
            for thread in turns {
                model.selectConversation(thread.id, in: first.id)
                model.draft = "Snapshot turn"
                model.send()
                let connection = try XCTUnwrap(connections.last)
                started.append((connection, try XCTUnwrap(connection.prompts.last, "No turn started in \(thread.title)")))
            }
            model.selectConversation(active.id, in: first.id)
            started[1].connection.onEvent?(.toolApproval(ToolApproval(
                requestID: "snapshot", threadID: approval.id, turnID: started[1].prompt.turnID, tool: "write", details: "{}")))
            started[2].connection.onEvent?(.finished(turnID: started[2].prompt.turnID, [], error: nil))
            started[3].connection.onEvent?(.finished(turnID: started[3].prompt.turnID, [], error: "The request failed."))
        }
        if let settingsPage { model.openSettings(settingsPage, anchor: settingsAnchor) }
        if scheduledTasks {
            model.openScheduledTasks(task: baseName == "scheduled-task" ? model.automationTasks.first?.id : nil)
        }
        if addProjectQuery != nil { model.openFolder() }
        XCTAssertNil(model.startupFailure)
        let suite = "DesignSnapshot.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // Appearance shows its nested two-line folder rows switch only while project grouping is on.
        if baseName.hasPrefix("sidebar-folders") || settingsPage == .appearance || scheduledTasks {
            defaults.set(true, forKey: SidebarPreference.groupByProject)
        }
        if baseName == "sidebar-folders-multiline" || scheduledTasks {
            defaults.set(true, forKey: SidebarPreference.folderRowsMultiline)
        }
        if collapsed { defaults.set(true, forKey: "sidebarHidden") }
        let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)!
        let pasteboard = NSPasteboard(name: .init("dev.tncode.design.\(UUID().uuidString)"))
        let appearanceSettings = AppearanceSettings(defaults: defaults)
        appearanceSettings.lightTheme = theme
        appearanceSettings.darkTheme = theme
        // TNCODE_DESIGN_SEPARATE_FONTS=1 shows Typography's prompt, code and terminal rows.
        if ProcessInfo.processInfo.environment["TNCODE_DESIGN_SEPARATE_FONTS"] == "1" {
            appearanceSettings.typography.separate = true
        }
        let product = WorkspaceView(model: model, chatWidthMode: .comfortable, browserDefaults: defaults,
                                    workspacePasteboard: pasteboard)
            .modifier(SettingsPresentation(model: model, appearance: appearanceSettings,
                                           browserDefaults: defaults, pasteboard: pasteboard, openWelcome: {}))
            .defaultAppStorage(defaults)
            .environment(\.colorScheme, scheme)
            .environment(\.t3Themes, T3ThemeChoice(light: theme, dark: theme))
            .t3Typography(appearanceSettings.typography)
            .background(WindowChrome().frame(width: 0, height: 0))
            .frame(width: Self.size.width, height: Self.size.height)
            .ignoresSafeArea()
        let host = NSHostingView(rootView: product)
        host.sizingOptions = []
        host.appearance = appearance
        let window = snapshots.makeOffscreenWindow(size: Self.size,
                                                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                                   appearance: appearance)
        window.contentView = host
        window.styleMask.insert(.fullSizeContentView)
        window.setFrame(NSRect(origin: .init(x: -10000, y: -10000), size: Self.size), display: false)
        for _ in 0..<12 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.06))
        }
        if let addProjectQuery {
            // Wait for the fixture ghq to list its repositories, then type the query.
            for _ in 0..<30 {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
                host.layoutSubtreeIfNeeded()
            }
            if !addProjectQuery.isEmpty {
                func field(in view: NSView) -> NSTextField? {
                    if let field = view as? NSTextField, field.isEditable,
                       field.placeholderString == String(localized: "Search repositories or paste a Git URL") { return field }
                    return view.subviews.lazy.compactMap(field).first
                }
                let search = try XCTUnwrap(field(in: host), "Add project's search field")
                XCTAssertTrue(window.makeFirstResponder(search))
                let editor = try XCTUnwrap(search.currentEditor() as? NSTextView)
                editor.insertText(addProjectQuery, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            }
            for _ in 0..<12 {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
                host.layoutSubtreeIfNeeded()
            }
        }
        host.layoutSubtreeIfNeeded()
        let scale = 2
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(Self.size.width) * scale,
            pixelsHigh: Int(Self.size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = Self.size
        let frameView = host.superview ?? host
        appearance.performAsCurrentDrawingAppearance { frameView.cacheDisplay(in: frameView.bounds, to: bitmap) }
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: snapshots.directory.appending(path: "\(name)-\(scheme == .dark ? "dark" : "light").png"))
        window.close()
    }
}

@MainActor private final class SnapshotConnection: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private let messages: [ChatMessage]
    private(set) var prompts: [SendPrompt] = []

    init(messages: [ChatMessage]) { self.messages = messages }

    func send(_ command: any Encodable) throws {
        if command is OpenConversation { onEvent?(.ready(messages, supportsImages: false)) }
        if let prompt = command as? SendPrompt { prompts.append(prompt) }
    }

    func close() {}
}

/// Routes Bundle.main lookups to a chosen .lproj while rendering design snapshots.
final class DesignLocalizedBundle: Bundle, @unchecked Sendable {
    nonisolated(unsafe) static var override: Bundle?

    override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        if let override = Self.override {
            return override.localizedString(forKey: key, value: value, table: tableName)
        }
        return super.localizedString(forKey: key, value: value, table: tableName)
    }

    /// Foundation and SwiftUI resolve strings through several NSBundle entry points; route them all here.
    static func installOverrides() {
        typealias Four = @convention(block) (AnyObject, NSString, NSString?, NSString?, AnyObject?) -> AnyObject
        typealias Three = @convention(block) (AnyObject, NSString, NSString?, NSString?) -> AnyObject
        func resolve(_ key: NSString, _ value: NSString?, _ table: NSString?) -> String {
            (override ?? Bundle(for: DesignLocalizedBundle.self))
                .localizedString(forKey: key as String, value: value as String?, table: table as String?)
        }
        let strings: Four = { _, key, value, table, _ in resolve(key, value, table) as NSString }
        let attributed: Four = { _, key, value, table, _ in NSAttributedString(string: resolve(key, value, table)) }
        let attributedThree: Three = { _, key, value, table in NSAttributedString(string: resolve(key, value, table)) }
        for name in ["localizedStringForKey:value:table:localizations:", "localizedStringForKey:value:table:localization:",
                     "_localizedStringForKey:value:table:localizations:"] {
            class_replaceMethod(self, NSSelectorFromString(name), imp_implementationWithBlock(strings), "@@:@@@@")
        }
        class_replaceMethod(self, NSSelectorFromString("localizedAttributedStringForKey:value:table:localization:"),
                            imp_implementationWithBlock(attributed), "@@:@@@@")
        class_replaceMethod(self, NSSelectorFromString("localizedAttributedStringForKey:value:table:"),
                            imp_implementationWithBlock(attributedThree), "@@:@@@")
    }
}

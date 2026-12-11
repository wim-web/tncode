import Combine
import Foundation

enum SettingsPage: String, CaseIterable, Identifiable {
    case general, threads, appearance, chat, project, model, sourceControl = "source-control"
    case diffs, keybindings, worktrees, usage, browser, archived, about
    case automation = "scheduled-tasks"
    case remote = "remote-access"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .threads: String(localized: "Threads")
        case .appearance: String(localized: "Appearance")
        case .chat: String(localized: "Chat")
        case .project: String(localized: "Projects")
        case .model: String(localized: "Providers")
        case .sourceControl: String(localized: "Source control & issues")
        case .diffs: String(localized: "Diffs & pull requests")
        case .keybindings: String(localized: "Keybindings")
        case .worktrees: String(localized: "Worktrees")
        case .automation: String(localized: "Scheduled tasks")
        case .usage: String(localized: "Usage")
        case .browser: String(localized: "Browser")
        case .remote: String(localized: "Remote access")
        case .archived: String(localized: "Archive")
        case .about: String(localized: "About")
        }
    }

    var icon: String {
        switch self {
        case .general: "slider.horizontal.3"
        case .threads: "bubble.left.and.bubble.right"
        case .appearance: "paintpalette"
        case .chat: "text.bubble"
        case .project: "macwindow"
        case .model: "cpu"
        case .sourceControl: "arrow.triangle.branch"
        case .diffs: "plus.forwardslash.minus"
        case .keybindings: "keyboard"
        case .worktrees: "folder"
        case .automation: "clock"
        case .usage: "chart.bar"
        case .browser: "globe"
        case .remote: "iphone"
        case .archived: "archivebox"
        case .about: "info.circle"
        }
    }

    /// Pages that open with "Applying settings for [project] on [machine]".
    var showsScopeSentence: Bool { [.threads, .project, .archived].contains(self) }

    /// Earlier page names, still matched by settings search.
    var searchAliases: String {
        switch self {
        case .project: "Project Overview"
        case .model: "Model Settings"
        case .sourceControl: "Source Control"
        case .browser: "Browser Settings"
        default: ""
        }
    }

    /// Navigation groups in T3 Code's order. Untitled groups are separated by space only.
    static let navigationGroups: [(title: String?, pages: [SettingsPage])] = [
        (nil, [.general, .appearance, .chat, .diffs, .keybindings]),
        ("Agents", [.model, .threads, .automation, .browser, .remote]),
        ("Code", [.project, .sourceControl, .worktrees]),
        (nil, [.about, .archived])
    ]
}

enum SidebarPreference {
    static let groupByProject = "groupThreadsByProject"
    /// T3 Code's `boringSidebarMultilineRows`: folder threads on two lines.
    static let folderRowsMultiline = "sidebarFolderRowsMultiline"
}

enum SettingsAnchor: String {
    case groupByProject = "boring-sidebar"
    case folderRowsMultiline = "boring-sidebar-multiline"
    case language
    case defaultModel = "default-model"
    case newThreadModel = "new-thread-model"
    case projectPermissions = "project-permissions"
    case basePermission = "provider-permissions"
    case newThreads = "new-threads"
    case theme
    case archiveConfirmation = "archive-confirmation"
    case terminalCloseConfirmation = "terminal-close-confirmation"
    case archive
    case snoozeOptions = "snooze-options"
    case responseStreaming = "response-streaming"
    case automaticThreadTitles = "automatic-thread-titles"
    case threadTitleInterval = "thread-title-interval"
    case threadTitleModel = "thread-title-model"
    case watchNewPullRequestLinks = "watch-new-pull-request-links"
    case pullRequestWatchReactions = "pull-request-watch-reactions"
    case proactivePullRequestPanels = "proactive-pull-request-panels"
    case autoSettleOnMerge = "auto-settle-merged-threads"
    case autoSettleInactivity = "auto-settle-inactive-threads"
    case autoSettleKeepPullRequests = "auto-settle-keep-pull-requests"
    case toolApprovals = "tool-approvals"
    case addProjectStartsIn = "add-project-starts-in"
    case worktreeLocation = "storage-worktrees-location"
    case startFromRemote = "start-from-origin"
    case colorScheme = "appearance-color-scheme"
    case chatWidth = "appearance-chat-width"
    case sidebarLimits = "sidebar-limits"
    case environmentIdentification = "environment-identification"
    case threadDetailsItems = "thread-details-items"
    case interfaceFont = "interface-font"
    case promptFont = "prompt-font"
    case codeFont = "code-font"
    case terminalFont = "terminal-font"
    case separateFonts = "separate-fonts"
    case fontSmoothing = "font-smoothing"
    case wordWrap = "word-wrap"
    case hideWhitespaceChanges = "hide-whitespace-changes"
    case pullRequestLinks = "pull-request-links-open-in-app"
    case sendShortcut = "send-shortcut"
    case followUpBehavior = "follow-up-behavior"
    case sideThreadOpenTarget = "side-thread-open-target"
    case accountSignIn = "provider-account-sign-in"
    case endpoint = "endpoint"
    case contextWindow = "context-window"
    case localTools = "local-tools"
    case localImages = "local-images"
    case apiKey = "key-input"
    case compactIdleThreads = "compact-idle-threads"
    case commitWritingStyle = "commit-writing-style"
    case commitWriterModel = "source-control-writer-model"
    case reviewGuides = "review-guides"
    case searchEngine = "browser-search-engine"
    case customSearchURL = "browser-custom-search-url"
    case appVersion = "app-version"
    case licenses = "licenses-search"
    case welcomePage = "welcome-page"
    case keybindings

    var requiresAllProjects: Bool {
        switch self {
        case .automaticThreadTitles, .threadTitleInterval, .threadTitleModel: true
        default: false
        }
    }
}

enum SettingsDeepLink: Equatable {
    case page(SettingsPage)
    case archiveConfirmation
    case terminalCloseConfirmation
    case wordWrap
    case hideWhitespaceChanges
    case archivedThreads
    case licenses
    case version
    case project(UUID)
    case projectPermissions(UUID)
    case basePermission

    private static let pages: [String: SettingsPage] = [
        "": .general, "/": .general, "/general": .general, "/threads": .threads,
        "/appearance": .appearance, "/chat": .chat, "/model": .model, "/source-control": .sourceControl,
        "/diffs": .diffs, "/keybindings": .keybindings, "/worktrees": .worktrees, "/usage": .usage, "/browser": .browser,
        "/archived": .archived, "/about": .about, "/remote-access": .remote
    ]

    static func handles(_ url: URL) -> Bool {
        url.scheme?.lowercased() == ThreadLink.scheme &&
            ["settings", "usage", "projects"].contains(url.host?.lowercased())
    }

    init?(url: URL) {
        guard Self.handles(url), let host = url.host?.lowercased() else { return nil }
        let authority = "\(ThreadLink.scheme)://\(host)"
        let text = url.absoluteString
        guard text.prefix(authority.count).lowercased() == authority else { return nil }
        let route = text.dropFirst(authority.count)
        switch (host, route) {
        case ("usage", ""), ("usage", "/"):
            self = .page(.usage)
        case ("settings", "/open-source-licenses"):
            self = .licenses
        case ("settings", "/about#app-version"):
            self = .version
        case ("settings", "/general#archive-confirmation"):
            self = .archiveConfirmation
        case ("settings", "/general#terminal-close-confirmation"):
            self = .terminalCloseConfirmation
        case ("settings", "/appearance#word-wrap"):
            self = .wordWrap
        case ("settings", "/diffs#hide-whitespace-changes"):
            self = .hideWhitespaceChanges
        case ("settings", "/archived#archive"):
            self = .archivedThreads
        case ("settings", "/model#provider-permissions"):
            self = .basePermission
        case ("settings", _) where route.hasPrefix("/threads?project=") && route.hasSuffix("#project-permissions"):
            let rawID = route.dropFirst("/threads?project=".count).dropLast("#project-permissions".count)
            guard let id = UUID(uuidString: String(rawID)) else { return nil }
            self = .projectPermissions(id)
        case ("settings", _):
            if let page = Self.pages[String(route)] {
                self = .page(page)
            } else {
                let prefix = "/projects?project="
                guard route.hasPrefix(prefix),
                      let id = UUID(uuidString: String(route.dropFirst(prefix.count))) else { return nil }
                self = .project(id)
            }
        case ("projects", _):
            guard route.first == "/", let id = UUID(uuidString: String(route.dropFirst())) else { return nil }
            self = .project(id)
        default:
            return nil
        }
    }

    var page: SettingsPage {
        switch self {
        case .page(let page): page
        case .archiveConfirmation, .terminalCloseConfirmation: .general
        case .wordWrap: .appearance
        case .hideWhitespaceChanges: .diffs
        case .archivedThreads: .archived
        case .licenses, .version: .about
        case .project: .project
        case .projectPermissions: .threads
        case .basePermission: .model
        }
    }

    var projectID: UUID? {
        switch self {
        case .project(let id), .projectPermissions(let id): id
        default: nil
        }
    }

    var anchor: SettingsAnchor? {
        switch self {
        case .licenses: .licenses
        case .version: .appVersion
        case .archiveConfirmation: .archiveConfirmation
        case .terminalCloseConfirmation: .terminalCloseConfirmation
        case .wordWrap: .wordWrap
        case .hideWhitespaceChanges: .hideWhitespaceChanges
        case .archivedThreads: .archive
        case .projectPermissions: .projectPermissions
        case .basePermission: .basePermission
        default: nil
        }
    }
}

@MainActor
final class SettingsRequest: ObservableObject, Identifiable {
    struct Destination: Equatable {
        let navigationID: UUID?
        let page: SettingsPage
        let anchor: SettingsAnchor?
        let projectID: UUID?
        /// A command whose row on Settings › Keybindings to scroll to.
        var keybinding: KeybindingCommand? = nil
        var provider: Provider? = nil
    }

    let id = UUID()
    @Published private(set) var destination: Destination
    /// Incremented when the user clicks outside the modal; Settings validates fields before closing.
    @Published private(set) var closeRequests = 0

    func requestClose() { closeRequests += 1 }

    var page: SettingsPage { destination.page }
    var projectID: UUID? { destination.projectID }

    init(page: SettingsPage, anchor: SettingsAnchor?, projectID: UUID?, focusDestination: Bool = false,
         keybinding: KeybindingCommand? = nil, provider: Provider? = nil) {
        destination = Destination(navigationID: focusDestination ? UUID() : nil,
                                  page: page, anchor: anchor, projectID: projectID, keybinding: keybinding,
                                  provider: provider)
    }

    func navigate(to page: SettingsPage, anchor: SettingsAnchor?, projectID: UUID?, keybinding: KeybindingCommand? = nil) {
        let scope = anchor?.requiresAllProjects == true ? nil : projectID ?? destination.projectID
        destination = Destination(navigationID: UUID(), page: page, anchor: anchor,
                                  projectID: scope, keybinding: keybinding)
    }

    /// The scope sentence's project menu: a project, or nil for All projects.
    func selectProject(_ projectID: UUID?) {
        guard projectID != destination.projectID else { return }
        destination = Destination(navigationID: destination.navigationID, page: destination.page, anchor: nil,
                                  projectID: projectID)
    }
}

enum SettingsFocus: Hashable {
    case search, heading
    case anchor(SettingsAnchor)
}

struct SettingsSearchResult: Identifiable {
    let page: SettingsPage
    var anchor: SettingsAnchor? = nil
    let title: String
    let keywords: String
    /// A keybinding's row; such results come after the settings themselves, as in T3 Code.
    var keybinding: KeybindingCommand? = nil
    var id: String { keybinding.map { "keybinding-\($0.rawValue)" } ?? anchor?.rawValue ?? page.rawValue }
    var secondary: Bool { keybinding != nil }
}

struct SettingsSearchAvailability {
    var hasProjectScope: Bool
    var usesCustomSearch: Bool

    func includes(_ result: SettingsSearchResult) -> Bool {
        return switch result.anchor {
        case .customSearchURL: usesCustomSearch
        case .projectPermissions: hasProjectScope
        default: true
        }
    }
}

extension SettingsSearchAvailability {
    @MainActor
    init(model: WorkspaceModel, project: Project?, browser: BrowserSearchSettings) {
        self.init(hasProjectScope: project != nil, usesCustomSearch: browser.engine == .custom)
    }
}

struct SettingsSearch {
    var query = "" { didSet { selectedIndex = 0 } }
    private var selectedIndex = 0

    var isSearching: Bool { query.contains { !$0.isWhitespace } }

    func selected(in results: [SettingsSearchResult]) -> SettingsSearchResult? {
        results.isEmpty ? nil : results[min(selectedIndex, results.count - 1)]
    }

    mutating func move(by offset: Int, in results: [SettingsSearchResult]) {
        guard !results.isEmpty else { return }
        selectedIndex = (min(selectedIndex, results.count - 1) + offset + results.count) % results.count
    }

    func results(available: SettingsSearchAvailability) -> [SettingsSearchResult] {
        let words = Self.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let phrase = words.joined(separator: " ")
        return Self.availableResults(available).compactMap { result -> (rank: Int, result: SettingsSearchResult)? in
            // Match the title as shown (localized) and in English, so either language finds it.
            let shownTitle = NSLocalizedString(result.title, comment: "")
            let titles = Set([Self.fold(shownTitle), Self.fold(result.title)])
            if titles.contains(phrase) { return (0, result) }
            if titles.contains(where: { $0.hasPrefix(phrase) }) { return (1, result) }
            if titles.contains(where: { title in words.allSatisfy(title.contains) }) { return (2, result) }
            let fields = Self.fold("\(shownTitle) \(result.title) \(result.page.title) \(result.page.searchAliases) \(result.keywords)")
            return words.allSatisfy(fields.contains) ? (3, result) : nil
        }.sorted { ($0.result.secondary ? 1 : 0, $0.rank) < ($1.result.secondary ? 1 : 0, $1.rank) }.map(\.result)
    }

    static func availableResults(_ availability: SettingsSearchAvailability) -> [SettingsSearchResult] {
        index.filter(availability.includes)
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private static let index: [SettingsSearchResult] = baseIndex + keybindingIndex

    /// Each command's row on Settings › Keybindings, found by its label, its name and its default keys.
    private static let keybindingIndex: [SettingsSearchResult] = KeybindingCommand.supported
        .sorted { $0.englishTitle.localizedStandardCompare($1.englishTitle) == .orderedAscending }
        .map { command in
            let keys = KeybindingCommand.defaultRules.filter { $0.command == command.rawValue }.map(\.key)
            return SettingsSearchResult(page: .keybindings, title: command.englishTitle,
                                        keywords: ([command.rawValue] + keys).joined(separator: " "), keybinding: command)
        }

    private static let baseIndex: [SettingsSearchResult] = [
        .init(page: .general, title: "General", keywords: "preferences confirmations display"),
        .init(page: .general, anchor: .archiveConfirmation, title: "Archive confirmation",
              keywords: "ask before thread second click inline action"),
        .init(page: .general, anchor: .terminalCloseConfirmation, title: "Terminal close confirmation",
              keywords: "ask before delete stop process shell console history"),
        .init(page: .general, anchor: .language, title: "Language",
              keywords: "locale translation english japanese 日本語 system default"),
        .init(page: .appearance, title: "Appearance", keywords: "theme colors interface typography"),
        .init(page: .appearance, anchor: .colorScheme, title: "Color scheme", keywords: "appearance light dark system mode"),
        .init(page: .appearance, anchor: .theme, title: "Themes", keywords: "appearance colors palette custom import"),
        .init(page: .appearance, anchor: .chatWidth, title: "Chat width",
              keywords: "wide full width column layout messages composer monitor"),
        .init(page: .appearance, anchor: .threadDetailsItems, title: "Thread details",
              keywords: "customize show hide panel card environment editor branch pull request changes lineage side chats"),
        .init(page: .appearance, anchor: .sidebarLimits, title: "Usage limits in sidebar",
              keywords: "rate limits quota remaining ring gauge subscription claude chatgpt copilot"),
        .init(page: .appearance, anchor: .groupByProject, title: "Group sidebar by project",
              keywords: "boring sidebar folders project tree classic"),
        .init(page: .appearance, anchor: .folderRowsMultiline, title: "Two-line folder rows",
              keywords: "sidebar folder rows multiline agent details"),
        .init(page: .appearance, anchor: .environmentIdentification, title: "Environment identification",
              keywords: "dev nightly latest channel artwork pill label hide none"),
        .init(page: .appearance, anchor: .interfaceFont, title: "Interface font",
              keywords: "typography family size system sans"),
        .init(page: .appearance, anchor: .promptFont, title: "Prompt font",
              keywords: "typography family size composer input"),
        .init(page: .appearance, anchor: .codeFont, title: "Code font",
              keywords: "typography family size monospace code blocks diffs file previews"),
        .init(page: .appearance, anchor: .terminalFont, title: "Terminal font",
              keywords: "typography family size monospace output"),
        .init(page: .appearance, anchor: .separateFonts, title: "Separate fonts",
              keywords: "typography advanced prompt code terminal font family size individually"),
        .init(page: .appearance, anchor: .fontSmoothing, title: "Font smoothing",
              keywords: "typography text grayscale anti aliasing macos thin"),
        .init(page: .appearance, anchor: .wordWrap, title: "Word wrap", keywords: "long lines code blocks diffs file previews"),
        .init(page: .chat, title: "Chat", keywords: "composer follow-ups subagents side chats"),
        .init(page: .chat, anchor: .sendShortcut, title: "Send shortcut",
              keywords: "enter return command ctrl multiline prompt new line composer"),
        .init(page: .chat, anchor: .followUpBehavior, title: "Follow-up behavior",
              keywords: "queue steer running turn send default behavior composer"),
        .init(page: .chat, anchor: .sideThreadOpenTarget, title: "Open subagents and side chats in",
              keywords: "subagent side chat thread side panel main view right panel click command middle"),
        .init(page: .diffs, title: "Diffs & pull requests", keywords: "git changes"),
        .init(page: .diffs, anchor: .pullRequestLinks, title: "Open pull request links in the app",
              keywords: "github pr link browser right panel"),
        .init(page: .diffs, anchor: .hideWhitespaceChanges, title: "Hide whitespace changes",
              keywords: "diff ignore spaces edits default"),
        .init(page: .keybindings, title: "Keybindings", keywords: "keyboard shortcuts hotkeys commands bindings json"),
        .init(page: .model, title: "Providers",
              keywords: "provider pi claude chatgpt copilot openai anthropic local endpoint models favorites launch arguments cli approve trust"),
        .init(page: .model, anchor: .basePermission, title: "Base permission",
              keywords: "provider permissions default runtime mode supervised automatic review full access"),
        .init(page: .model, anchor: .apiKey, title: "API key", keywords: "provider credentials authentication keychain"),
        .init(page: .model, anchor: .compactIdleThreads, title: "Compact idle threads",
              keywords: "claude context compaction idle cache tokens usage summary resume"),
        .init(page: .threads, title: "Threads", keywords: "new projects new threads snooze text generation"),
        .init(page: .threads, anchor: .addProjectStartsIn, title: "Add project starts in",
              keywords: "base directory folder browser path home"),
        .init(page: .threads, anchor: .defaultModel, title: "Default model",
              keywords: "new thread project provider reasoning effort"),
        .init(page: .threads, anchor: .newThreadModel, title: "Start new threads with",
              keywords: "model priority last picked sticky remember previous project default composer"),
        .init(page: .threads, anchor: .projectPermissions, title: "Permissions by provider",
              keywords: "project override base setting runtime mode supervised approvals auto accept edits full access"),
        .init(page: .threads, anchor: .newThreads, title: "New threads",
              keywords: "default workspace mode draft local worktree current checkout"),
        .init(page: .threads, anchor: .watchNewPullRequestLinks, title: "Automatically watch linked pull requests",
              keywords: "automatic watch monitoring PR link"),
        .init(page: .threads, anchor: .pullRequestWatchReactions, title: "Watched pull request changes",
              keywords: "watch PR reaction conflict checks CI failure fix automatically comments reviews merged closed report"),
        .init(page: .threads, anchor: .proactivePullRequestPanels, title: "Proactive pull request panels",
              keywords: "automatically open right panel PR linked items"),
        .init(page: .threads, anchor: .autoSettleOnMerge, title: "Auto-settle merged threads",
              keywords: "pull request close merge sidebar settled"),
        .init(page: .threads, anchor: .autoSettleInactivity, title: "Auto-settle inactive threads",
              keywords: "settle idle sidebar inactivity days"),
        .init(page: .threads, anchor: .autoSettleKeepPullRequests, title: "Keep threads with a linked pull request",
              keywords: "keep open pull request exclude idle inactivity settle"),
        .init(page: .threads, anchor: .toolApprovals, title: "Tool approvals",
              keywords: "approve ask confirm agent mcp tncode tools pull request create merge review issue scheduled task permission auto"),
        .init(page: .threads, anchor: .snoozeOptions, title: "Snooze options",
              keywords: "snooze presets times later tonight tomorrow next week remind"),
        .init(page: .threads, anchor: .responseStreaming, title: "Response streaming",
              keywords: "text generation reply answer stream paragraphs live typing wait full response turn"),
        .init(page: .threads, anchor: .automaticThreadTitles, title: "Automatic thread titles",
              keywords: "name rename generated text generation first message"),
        .init(page: .threads, anchor: .threadTitleInterval, title: "Thread title update interval",
              keywords: "automatic thread titles frequency regenerate every message"),
        .init(page: .threads, anchor: .threadTitleModel, title: "Thread title model",
              keywords: "automatic thread titles generation provider account separate inherit"),
        .init(page: .browser, title: "Browser", keywords: "web preview browsing"),
        .init(page: .browser, anchor: .searchEngine, title: "Search engine",
              keywords: "address bar duckduckgo google bing brave kagi ecosia custom url"),
        .init(page: .browser, anchor: .customSearchURL, title: "Custom search URL", keywords: "browser search template %s"),
        .init(page: .remote, title: "Remote access",
              keywords: "phone iphone ipad mobile web tailscale serve paired devices pairing code qr remove"),
        .init(page: .project, title: "Project overview", keywords: "name icon emoji image checkout remove delete"),
        .init(page: .sourceControl, title: "Source control & issues", keywords: "git commits pull requests"),
        .init(page: .sourceControl, anchor: .commitWritingStyle, title: "Commit and pull request writing",
              keywords: "commit messages pull request titles descriptions conventions conventional custom instructions"),
        .init(page: .sourceControl, anchor: .commitWriterModel, title: "Source control writer model",
              keywords: "commit messages pull request text branch names model"),
        .init(page: .sourceControl, anchor: .reviewGuides, title: "Review guides",
              keywords: "pull request guide model writer instructions code review"),
        .init(page: .automation, title: "Scheduled tasks", keywords: "automation recurring GitHub trigger issue pull request"),
        .init(page: .worktrees, title: "Worktrees", keywords: "checkout creation"),
        .init(page: .worktrees, anchor: .worktreeLocation, title: "Worktree location",
              keywords: "worktree location folder directory path drive external disk"),
        .init(page: .worktrees, anchor: .startFromRemote, title: "Start from remote",
              keywords: "new worktrees default origin upstream branch fetch"),
        .init(page: .archived, title: "Archive", keywords: ""),
        .init(page: .archived, anchor: .archive, title: "Archived threads", keywords: "restore reopen deleted history projects"),
        .init(page: .about, title: "About", keywords: "app version"),
        .init(page: .about, anchor: .appVersion, title: "Version",
              keywords: "about app version build check for updates download install upgrade release 更新 アップデート"),
        .init(page: .about, anchor: .welcomePage, title: "Welcome page",
              keywords: "onboarding setup first run getting started agents import projects"),
        .init(page: .about, anchor: .licenses, title: "Open source licenses",
              keywords: "dependencies third-party notices assets"),
    ]
}

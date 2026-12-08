import Foundation

/// The commit a release build came from. `build-app.sh` writes it into Info.plist, and the release workflow names
/// each GitHub release after it, so the app can tell whether a newer build is out.
struct AppBuild: Equatable, Sendable {
    /// Where the release workflow publishes the app (`.github/workflows/release.yml`).
    static let repository = "wim-web/tncode"

    let version: AppVersion
    /// The full commit hash.
    let commit: String
    let commitTime: Date
    let bundleIdentifier: String
    let bundleURL: URL

    /// Nil for a Dev build and for a binary without the commit (`swift run`, tests): those do not update themselves.
    init?(info: [String: Any], bundleURL: URL) {
        guard AppEdition(info: info).stage == .release,
              let version = (info["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init),
              let commit = info["TNCodeCommit"] as? String, commit.count == 40, commit.hasPrefix(version.commitPrefix),
              let time = (info["TNCodeCommitTime"] as? NSNumber)?.doubleValue,
              let bundleIdentifier = info["CFBundleIdentifier"] as? String else { return nil }
        self.version = version
        self.commit = commit
        commitTime = Date(timeIntervalSince1970: time)
        self.bundleIdentifier = bundleIdentifier
        self.bundleURL = bundleURL
    }

    static func current(bundle: Bundle = .main) -> AppBuild? {
        AppBuild(info: bundle.infoDictionary ?? [:], bundleURL: bundle.bundleURL)
    }
}

/// A build's name: the commit's day and its short hash, such as `2026.12.07-7b22839`. Release tags add a `v`.
struct AppVersion: Equatable, Hashable, Sendable, CustomStringConvertible {
    let description: String
    /// The short hash after the day.
    let commitPrefix: String

    init?(_ text: String) {
        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].wholeMatch(of: #/\d{4}\.\d{2}\.\d{2}/#) != nil,
              parts[1].wholeMatch(of: #/[0-9a-f]{7,40}/#) != nil else { return nil }
        description = text
        commitPrefix = String(parts[1])
    }
}

/// One published build: a GitHub release whose tag is `v<version>` and which carries `tncode.zip`.
struct AppRelease: Equatable, Sendable {
    static let assetName = "tncode.zip"
    /// T3 Code's MAX_RELEASE_NOTE_ITEM_LENGTH.
    static let maxChangeLength = 220

    let version: AppVersion
    let publishedAt: Date
    /// The commit subjects the workflow lists in the release notes, newest first.
    let changes: [String]
    let pageURL: URL
    let downloadURL: URL

    private struct Payload: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }

        let tag_name: String
        let html_url: URL
        let body: String?
        let draft: Bool
        let prerelease: Bool
        let published_at: Date?
        let assets: [Asset]
    }

    /// GitHub's list of releases. Drafts, prereleases and releases without the app are left out.
    static func parse(_ data: Data) throws -> [AppRelease] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([Payload].self, from: data).compactMap { release in
            guard !release.draft, !release.prerelease, release.tag_name.hasPrefix("v"),
                  let version = AppVersion(String(release.tag_name.dropFirst())),
                  let publishedAt = release.published_at,
                  let asset = release.assets.first(where: { $0.name == assetName }) else { return nil }
            return AppRelease(version: version, publishedAt: publishedAt, changes: changes(in: release.body ?? ""),
                              pageURL: release.html_url, downloadURL: asset.browser_download_url)
        }
    }

    /// The workflow writes one `- subject` line per commit. Other notes give their first line.
    static func changes(in body: String) -> [String] {
        let lines = body.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        let listed = lines.filter { $0.hasPrefix("- ") }.map { String($0.dropFirst(2)) }
        let changes = listed.isEmpty ? lines.first(where: { !$0.isEmpty }).map { [$0] } ?? [] : listed
        return changes.map { change in
            guard change.count > maxChangeLength else { return change }
            return String(change.prefix(maxChangeLength - 3)).trimmingCharacters(in: .whitespaces) + "..."
        }
    }
}

/// The releases a build has not caught up with, newest first.
struct AppUpdateOffer: Equatable, Sendable {
    /// T3 Code's release notes popover lists at most eight changes and links to the rest.
    static let shownChanges = 8

    let releases: [AppRelease]

    var latest: AppRelease { releases[0] }

    /// Every change since the running build, newest first.
    var changes: [String] { releases.flatMap(\.changes) }
    var shownChanges: [String] { Array(changes.prefix(Self.shownChanges)) }
    var omittedChangeCount: Int { max(0, changes.count - Self.shownChanges) }

    /// The releases after `build`'s own; past the build's release when GitHub has it, else published after its
    /// commit (a build from a branch or from a commit with no release yet). Nil when the build is up to date.
    init?(for build: AppBuild, in releases: [AppRelease]) {
        let sorted = releases.sorted { $0.publishedAt > $1.publishedAt }
        let newer: ArraySlice<AppRelease>
        if let own = sorted.firstIndex(where: { build.commit.hasPrefix($0.version.commitPrefix) }) {
            newer = sorted[..<own]
        } else {
            newer = sorted.prefix { $0.publishedAt > build.commitTime }
        }
        guard !newer.isEmpty else { return nil }
        self.releases = Array(newer)
    }

    init(releases: [AppRelease]) {
        precondition(!releases.isEmpty)
        self.releases = releases
    }

    static var releasesPage: URL { URL(string: "https://github.com/\(AppBuild.repository)/releases")! }
}

/// T3 Code's DesktopUpdateState, for a build that updates from GitHub releases.
struct AppUpdateState: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case disabled, idle, checking, upToDate, available, downloading, downloaded, error
    }

    enum ErrorContext: Equatable, Sendable {
        case check, download, install
    }

    var status: Status
    var offer: AppUpdateOffer?
    var downloadedVersion: AppVersion?
    var downloadPercent: Double?
    var message: String?
    var errorContext: ErrorContext?
    /// The version the last restart was meant to install, when the app came back without it.
    var notAppliedVersion: AppVersion?

    static let disabled = AppUpdateState(status: .disabled)

    var availableVersion: AppVersion? { offer?.latest.version }
    var enabled: Bool { status != .disabled }
}

/// What the update button does now (resolveDesktopUpdateButtonAction).
enum AppUpdateAction: Equatable {
    case download, install, none
}

extension AppUpdateState {
    var action: AppUpdateAction {
        if downloadedVersion != nil,
           status == .downloaded || (status == .error && (errorContext == nil || errorContext == .install)) {
            return .install
        }
        if status == .available { return .download }
        if status == .error, errorContext == .download, availableVersion != nil { return .download }
        return .none
    }

    /// canCheckForUpdate
    var canCheck: Bool {
        enabled && status != .checking && status != .downloading
    }

    /// isDesktopUpdateButtonDisabled: a click does nothing while the download runs.
    var actionDisabled: Bool { status == .downloading }

    /// getDesktopUpdateDisabledReason
    var disabledReason: String? {
        enabled ? nil : String(localized: "Automatic updates are not available in this build.")
    }

    /// getDesktopUpdateButtonTooltip
    var tooltip: String {
        let pending = downloadedVersion ?? availableVersion
        if let notAppliedVersion, status == .available || status == .downloaded, pending == notAppliedVersion {
            return String(localized: "Update \(notAppliedVersion.description) did not apply. Click to retry.")
        }
        if status == .available || status == .error, errorContext == .download, let availableVersion {
            return String(localized: "Download failed for \(availableVersion.description). Click to retry.")
        }
        switch status {
        case .available:
            guard let availableVersion else { return String(localized: "Update available ready to download") }
            return String(localized: "Update \(availableVersion.description) ready to download")
        case .downloading:
            guard let downloadPercent else { return String(localized: "Downloading update") }
            return String(localized: "Downloading update (\(Int(downloadPercent.rounded(.down)))%)")
        case .downloaded:
            if errorContext == .install, let downloadedVersion {
                return String(localized: "Install failed for \(downloadedVersion.description). Click to retry.")
            }
            guard let pending else { return String(localized: "Update ready downloaded. Click to restart and install.") }
            return String(localized: "Update \(pending.description) downloaded. Click to restart and install.")
        case .error:
            if errorContext == .install, let downloadedVersion {
                return String(localized: "Install failed for \(downloadedVersion.description). Click to retry.")
            }
            if let downloadedVersion {
                return String(localized: "Update \(downloadedVersion.description) downloaded. Click to restart and install.")
            }
            return message ?? String(localized: "Update failed")
        case .disabled, .idle, .checking, .upToDate:
            return String(localized: "Up to date")
        }
    }

    /// getDesktopUpdateIdleTooltip: what the round button says while it only checks.
    var idleTooltip: (title: String, detail: String?) {
        if let disabledReason { return (String(localized: "Updates unavailable"), disabledReason) }
        return (String(localized: "Check for updates"), nil)
    }

    /// The confirmation before the app quits to install (getDesktopUpdateInstallConfirmationMessage).
    var installConfirmationTitle: String {
        guard let version = downloadedVersion ?? availableVersion else {
            return String(localized: "Install update and restart tncode?")
        }
        return String(localized: "Install update \(version.description) and restart tncode?")
    }
}

/// How the sidebar's round update button looks (SidebarUpdatePill's resolveSidebarUpdatePresentation).
struct SidebarUpdatePresentation: Equatable {
    enum Icon: Equatable {
        case idle, checking, available, downloading, downloaded
    }

    let icon: Icon
    /// Filled with the control surface while an update is under way.
    let showsUpdate: Bool
    let tooltip: String
    /// The second line of the idle tooltip, such as why updates are off.
    let tooltipDetail: String?
    /// A click does nothing; a disabled idle button is drawn at 60%.
    let disabled: Bool
    /// Hovering shows the changes instead of the tooltip.
    let showsReleaseNotes: Bool

    init(state: AppUpdateState) {
        let action = state.action
        let downloading = state.status == .downloading
        let checking = state.status == .checking
        let details = action != .none || downloading
        icon = checking ? .checking
            : downloading ? .downloading
            : action == .install ? .downloaded
            : action == .download ? .available
            : .idle
        showsUpdate = details && !checking
        let idle = state.idleTooltip
        tooltip = details ? state.tooltip : checking ? String(localized: "Checking for updates…") : idle.title
        tooltipDetail = details || checking ? nil : idle.detail
        disabled = checking ? true : details ? state.actionDisabled : !state.canCheck
        showsReleaseNotes = details && !(state.offer?.changes.isEmpty ?? true)
    }
}

/// The About page's version row: its button and description (SettingsPanels' AboutSection).
struct AboutUpdatePresentation: Equatable {
    let buttonTitle: String
    let disabled: Bool
    let description: String
    /// Nil where the build cannot update.
    let tooltip: String?

    init(state: AppUpdateState) {
        let action = state.action
        buttonTitle = switch (action, state.status) {
        case (.download, _): String(localized: "Download")
        case (.install, _): String(localized: "Install")
        case (_, .checking): String(localized: "Checking…")
        case (_, .downloading): String(localized: "Downloading…")
        case (_, .upToDate): String(localized: "Up to Date")
        default: String(localized: "Check for Updates")
        }
        disabled = action == .none ? !state.canCheck : state.actionDisabled
        description = action == .download || action == .install ? String(localized: "Update available.")
            : state.disabledReason ?? String(localized: "Current version of the application.")
        tooltip = state.enabled ? state.tooltip : nil
    }
}

/// How long ago a release came out, as T3 Code's release notes put it: "today" or "3d ago".
enum AppReleaseAge {
    static func label(for date: Date, now: Date, calendar: Calendar = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date),
                                           to: calendar.startOfDay(for: now)).day ?? 0
        return days <= 0 ? String(localized: "today") : String(localized: "\(days)d ago")
    }
}

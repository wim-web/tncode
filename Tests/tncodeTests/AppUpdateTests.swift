import XCTest
@testable import tncode

@MainActor
final class AppUpdateTests: XCTestCase {
    private nonisolated static let ownCommit = "7b22839" + String(repeating: "0", count: 33)
    private var folders: [URL] = []

    override func tearDown() {
        for folder in folders {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        folders = []
        super.tearDown()
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("app-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        return folder
    }

    private static func info(version: String = "2026.12.07-7b22839", commit: String = ownCommit,
                             time: TimeInterval = 1_000) -> [String: Any] {
        ["CFBundleShortVersionString": version, "TNCodeCommit": commit, "TNCodeCommitTime": NSNumber(value: time),
         "CFBundleIdentifier": "dev.tncode.app", "CFBundleExecutable": "tncode"]
    }

    private func makeBuild(version: String = "2026.12.07-7b22839", commit: String = ownCommit, time: TimeInterval = 1_000,
                       bundleURL: URL = URL(fileURLWithPath: "/Applications/tncode.app")) throws -> AppBuild {
        try XCTUnwrap(AppBuild(info: Self.info(version: version, commit: commit, time: time), bundleURL: bundleURL))
    }

    private func release(_ hash: String, at time: TimeInterval, changes: [String] = ["Change"]) -> AppRelease {
        let version = "2026.12.08-\(hash)"
        return AppRelease(version: AppVersion(version)!, publishedAt: Date(timeIntervalSince1970: time), changes: changes,
                          pageURL: URL(string: "https://github.com/wim-web/tncode/releases/tag/v\(version)")!,
                          downloadURL: URL(string: "https://github.com/wim-web/tncode/releases/download/v\(version)/tncode.zip")!)
    }

    // MARK: Versions and releases

    func testVersionNamesTheCommitDayAndShortHash() {
        XCTAssertEqual(AppVersion("2026.12.07-7b22839")?.commitPrefix, "7b22839")
        for text in ["1.0", "2026.12.07", "26.12.07-7b22839", "2026.12.07-7B22839", "2026.12.07-7b2283", "v2026.12.07-7b22839"] {
            XCTAssertNil(AppVersion(text), text)
        }
    }

    func testOnlyReleaseBuildsWithTheirCommitCanUpdate() throws {
        let build = try makeBuild()
        XCTAssertEqual(build.version.description, "2026.12.07-7b22839")
        XCTAssertEqual(build.commitTime, Date(timeIntervalSince1970: 1_000))
        let url = URL(fileURLWithPath: "/Applications/tncode.app")
        var dev = Self.info()
        dev["TNCodeStage"] = "Dev"
        XCTAssertNil(AppBuild(info: dev, bundleURL: url), "A Dev build is rebuilt from its checkout.")
        XCTAssertNil(AppBuild(info: Self.info(version: "1.0"), bundleURL: url), "A build from outside Git has no version.")
        XCTAssertNil(AppBuild(info: Self.info(commit: "1234567" + String(repeating: "0", count: 33)), bundleURL: url))
        var undated = Self.info()
        undated["TNCodeCommitTime"] = nil
        XCTAssertNil(AppBuild(info: undated, bundleURL: url))
    }

    func testReleasesNeedTheirAppAndListTheirCommits() throws {
        func entry(_ tag: String, body: String = "- Change", draft: Bool = false, prerelease: Bool = false,
                   published: String? = "2026-12-08T01:00:00Z", asset: String = "tncode.zip") -> [String: Any] {
            ["tag_name": tag, "html_url": "https://github.com/wim-web/tncode/releases/tag/\(tag)", "body": body,
             "draft": draft, "prerelease": prerelease, "published_at": published ?? NSNull(),
             "assets": [["name": asset, "browser_download_url": "https://github.com/wim-web/tncode/releases/download/\(tag)/\(asset)"]]]
        }
        let data = try JSONSerialization.data(withJSONObject: [
            entry("v2026.12.08-1111111", body: "- First change (#60)\r\n- Second change (#59)\r\n"),
            entry("v2026.12.08-2222222", draft: true, published: nil),
            entry("v2026.12.08-3333333", prerelease: true),
            entry("v2026.12.08-4444444", asset: "notes.txt"),
            entry("nightly"),
            entry("v2026.12.07-7b22839", body: "Plain notes\nwith more lines", published: "2026-12-07T00:00:00Z"),
        ])
        let releases = try AppRelease.parse(data)
        XCTAssertEqual(releases.map(\.version.description), ["2026.12.08-1111111", "2026.12.07-7b22839"])
        XCTAssertEqual(releases[0].changes, ["First change (#60)", "Second change (#59)"])
        XCTAssertEqual(releases[1].changes, ["Plain notes"])
        XCTAssertEqual(releases[0].downloadURL.lastPathComponent, "tncode.zip")
        XCTAssertEqual(releases[1].publishedAt, ISO8601DateFormatter().date(from: "2026-12-07T00:00:00Z"))

        let long = AppRelease.changes(in: "- " + String(repeating: "x", count: 300))
        XCTAssertEqual(long.first?.count, AppRelease.maxChangeLength)
        XCTAssertEqual(long.first?.hasSuffix("..."), true)
    }

    func testOfferHoldsTheReleasesAfterTheBuildsOwn() throws {
        let build = try makeBuild()
        let own = release("7b22839", at: 1_100)
        let next = release("1111111", at: 1_200)
        let latest = release("2222222", at: 1_300)
        let offer = try XCTUnwrap(AppUpdateOffer(for: build, in: [next, own, latest]))
        XCTAssertEqual(offer.releases, [latest, next])
        XCTAssertEqual(offer.latest, latest)
        XCTAssertNil(AppUpdateOffer(for: build, in: [own]), "The build's own release is the newest.")
    }

    func testBuildWithoutAReleaseComparesPublishTimes() throws {
        let build = try makeBuild(version: "2026.12.07-abcdef0", commit: "abcdef0" + String(repeating: "0", count: 33),
                              time: 1_000)
        let older = release("1111111", at: 900)
        let newer = release("2222222", at: 1_100)
        XCTAssertEqual(AppUpdateOffer(for: build, in: [older, newer])?.releases, [newer])
        XCTAssertNil(AppUpdateOffer(for: build, in: [older]))
    }

    func testOfferShowsEightChangesNewestFirst() {
        let offer = AppUpdateOffer(releases: [
            release("2222222", at: 2, changes: (1...6).map { "New \($0)" }),
            release("1111111", at: 1, changes: (1...4).map { "Old \($0)" }),
        ])
        XCTAssertEqual(offer.shownChanges, (1...6).map { "New \($0)" } + ["Old 1", "Old 2"])
        XCTAssertEqual(offer.omittedChangeCount, 2)
    }

    // MARK: What the buttons say

    func testButtonsFollowTheUpdateState() {
        let offer = AppUpdateOffer(releases: [release("1111111", at: 2)])
        let version = offer.latest.version

        func check(_ state: AppUpdateState, action: AppUpdateAction, icon: SidebarUpdatePresentation.Icon,
                   tooltip: String, sidebarDisabled: Bool, aboutTitle: String, aboutDisabled: Bool,
                   file: StaticString = #filePath, line: UInt = #line) {
            let sidebar = SidebarUpdatePresentation(state: state)
            let about = AboutUpdatePresentation(state: state)
            XCTAssertEqual(state.action, action, file: file, line: line)
            XCTAssertEqual(sidebar.icon, icon, file: file, line: line)
            XCTAssertEqual(sidebar.tooltip, tooltip, file: file, line: line)
            XCTAssertEqual(sidebar.disabled, sidebarDisabled, file: file, line: line)
            XCTAssertEqual(about.buttonTitle, aboutTitle, file: file, line: line)
            XCTAssertEqual(about.disabled, aboutDisabled, file: file, line: line)
        }

        check(AppUpdateState(status: .idle), action: .none, icon: .idle, tooltip: "Check for updates",
              sidebarDisabled: false, aboutTitle: "Check for Updates", aboutDisabled: false)
        check(AppUpdateState(status: .checking), action: .none, icon: .checking, tooltip: "Checking for updates…",
              sidebarDisabled: true, aboutTitle: "Checking…", aboutDisabled: true)
        check(AppUpdateState(status: .upToDate), action: .none, icon: .idle, tooltip: "Check for updates",
              sidebarDisabled: false, aboutTitle: "Up to Date", aboutDisabled: false)
        check(AppUpdateState(status: .error, errorContext: .check), action: .none, icon: .idle,
              tooltip: "Check for updates", sidebarDisabled: false, aboutTitle: "Check for Updates", aboutDisabled: false)
        check(AppUpdateState(status: .available, offer: offer), action: .download, icon: .available,
              tooltip: "Update 2026.12.08-1111111 ready to download", sidebarDisabled: false,
              aboutTitle: "Download", aboutDisabled: false)
        check(AppUpdateState(status: .downloading, offer: offer, downloadPercent: 42.7), action: .none,
              icon: .downloading, tooltip: "Downloading update (42%)", sidebarDisabled: true,
              aboutTitle: "Downloading…", aboutDisabled: true)
        check(AppUpdateState(status: .downloaded, offer: offer, downloadedVersion: version), action: .install,
              icon: .downloaded, tooltip: "Update 2026.12.08-1111111 downloaded. Click to restart and install.",
              sidebarDisabled: false, aboutTitle: "Install", aboutDisabled: false)
        check(AppUpdateState(status: .error, offer: offer, errorContext: .download), action: .download,
              icon: .available, tooltip: "Download failed for 2026.12.08-1111111. Click to retry.",
              sidebarDisabled: false, aboutTitle: "Download", aboutDisabled: false)
        check(AppUpdateState(status: .error, offer: offer, downloadedVersion: version, errorContext: .install),
              action: .install, icon: .downloaded, tooltip: "Install failed for 2026.12.08-1111111. Click to retry.",
              sidebarDisabled: false, aboutTitle: "Install", aboutDisabled: false)
        check(AppUpdateState(status: .available, offer: offer, notAppliedVersion: version), action: .download,
              icon: .available, tooltip: "Update 2026.12.08-1111111 did not apply. Click to retry.",
              sidebarDisabled: false, aboutTitle: "Download", aboutDisabled: false)

        let disabled = SidebarUpdatePresentation(state: .disabled)
        XCTAssertEqual(disabled.tooltip, "Updates unavailable")
        XCTAssertEqual(disabled.tooltipDetail, "Automatic updates are not available in this build.")
        XCTAssertTrue(disabled.disabled)
        let about = AboutUpdatePresentation(state: .disabled)
        XCTAssertTrue(about.disabled)
        XCTAssertEqual(about.description, "Automatic updates are not available in this build.")
        XCTAssertNil(about.tooltip)

        XCTAssertEqual(AboutUpdatePresentation(state: AppUpdateState(status: .idle)).description,
                       "Current version of the application.")
        XCTAssertEqual(AboutUpdatePresentation(state: AppUpdateState(status: .available, offer: offer)).description,
                       "Update available.")
        XCTAssertTrue(SidebarUpdatePresentation(state: AppUpdateState(status: .available, offer: offer)).showsReleaseNotes)
        XCTAssertFalse(SidebarUpdatePresentation(state: AppUpdateState(status: .idle)).showsReleaseNotes)
        XCTAssertEqual(AppUpdateState(status: .downloaded, offer: offer, downloadedVersion: version).installConfirmationTitle,
                       "Install update 2026.12.08-1111111 and restart tncode?")
    }

    func testReleaseAgeCountsCalendarDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-09T12:00:00Z"))
        let earlierToday = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-09T00:30:00Z"))
        let threeDaysAgo = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-06T03:00:00Z"))
        XCTAssertEqual(AppReleaseAge.label(for: earlierToday, now: now, calendar: calendar), "today")
        XCTAssertEqual(AppReleaseAge.label(for: threeDaysAgo, now: now, calendar: calendar), "3d ago")
    }

    // MARK: Updater

    private final class Calls: @unchecked Sendable {
        var releases: Result<[AppRelease], Error> = .success([])
        var downloadError: Error?
        var quits = 0
        /// The updater holds its toasts weakly, as the workspace owns them.
        var toasts: ToastCenter?
    }

    private func makeUpdater(_ build: AppBuild?, directory: URL, calls: Calls) -> AppUpdater {
        let client = AppUpdateClient(
            releases: { try calls.releases.get() },
            download: { _, destination, progress in
                if let error = calls.downloadError { throw error }
                progress(0.5)
                try Data("zip".utf8).write(to: destination)
                progress(1)
            },
            unpack: { _, folder, _, _ in
                let app = folder.appendingPathComponent("tncode.app", isDirectory: true)
                try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
                return app
            })
        let updater = AppUpdater(build: build, directory: directory, client: client, quit: { calls.quits += 1 })
        let toasts = ToastCenter(schedulesWakeups: false)
        calls.toasts = toasts
        updater.toasts = toasts
        return updater
    }

    func testUpdateIsFoundDownloadedAndInstalledOnQuit() async throws {
        let folder = try temporaryFolder()
        let apps = folder.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: apps, withIntermediateDirectories: true)
        let directory = folder.appendingPathComponent("updates", isDirectory: true)
        let build = try makeBuild(bundleURL: apps.appendingPathComponent("tncode.app"))
        let calls = Calls()
        let newer = release("1111111", at: 1_200)
        calls.releases = .success([release("7b22839", at: 1_100), newer])
        let updater = makeUpdater(build, directory: directory, calls: calls)

        await updater.check(manual: false)
        XCTAssertEqual(updater.state.status, .available)
        XCTAssertEqual(updater.state.availableVersion, newer.version)

        await updater.download(notify: true)
        XCTAssertEqual(updater.state.status, .downloaded)
        XCTAssertEqual(updater.state.downloadedVersion, newer.version)
        XCTAssertNil(updater.state.downloadPercent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("tncode-\(newer.version).zip").path))
        let toast = try XCTUnwrap(updater.toasts?.toasts.first)
        XCTAssertEqual(toast.kind, .success)
        XCTAssertEqual(toast.title, "Update downloaded")
        XCTAssertEqual(toast.link?.url, newer.pageURL)

        updater.requestInstall(from: .aboutWindow)
        XCTAssertEqual(updater.installRequest?.origin, .aboutWindow)
        XCTAssertEqual(updater.installRequest?.title, "Install update 2026.12.08-1111111 and restart tncode?")

        updater.install()
        XCTAssertEqual(calls.quits, 1)
        XCTAssertEqual(updater.pendingInstall?.version, newer.version)
        XCTAssertEqual(updater.pendingInstall?.target, build.bundleURL)
        let marker = directory.appendingPathComponent("install.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))

        updater.cancelPendingInstall()
        XCTAssertNil(updater.pendingInstall)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "A cancelled quit leaves no install behind.")
        updater.launchPendingInstall(opener: "/usr/bin/false")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(AppUpdateInstaller.logName).path),
                       "Nothing starts without a pending install.")
    }

    func testNoNewerReleaseMeansUpToDate() async throws {
        let calls = Calls()
        calls.releases = .success([release("7b22839", at: 1_100)])
        let updater = makeUpdater(try makeBuild(), directory: try temporaryFolder(), calls: calls)
        await updater.check(manual: true)
        XCTAssertEqual(updater.state.status, .upToDate)
        XCTAssertNil(updater.state.offer)
    }

    func testFailedCheckToastsOnlyWhenAsked() async throws {
        let calls = Calls()
        calls.releases = .failure(AppUpdateError.status(503))
        let updater = makeUpdater(try makeBuild(), directory: try temporaryFolder(), calls: calls)

        await updater.check(manual: false)
        XCTAssertEqual(updater.state.status, .error)
        XCTAssertEqual(updater.state.errorContext, .check)
        XCTAssertEqual(updater.state.message, "GitHub responded with status 503.")
        XCTAssertEqual(updater.toasts?.toasts.count, 0)

        await updater.check(manual: true)
        XCTAssertEqual(updater.toasts?.toasts.first?.title, "Could not check for updates")
        XCTAssertEqual(updater.toasts?.toasts.first?.description, "GitHub responded with status 503.")
    }

    func testFailedDownloadOffersARetry() async throws {
        let directory = try temporaryFolder()
        let calls = Calls()
        calls.releases = .success([release("1111111", at: 1_200)])
        calls.downloadError = URLError(.networkConnectionLost)
        let updater = makeUpdater(try makeBuild(), directory: directory, calls: calls)
        await updater.check(manual: false)
        await updater.download(notify: true)
        XCTAssertEqual(updater.state.status, .error)
        XCTAssertEqual(updater.state.errorContext, .download)
        XCTAssertEqual(updater.state.action, .download)
        XCTAssertEqual(updater.toasts?.toasts.first?.title, "Could not download update")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testInstallStopsWhenTheAppCannotBeReplaced() async throws {
        let folder = try temporaryFolder()
        let locked = folder.appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked.path)
        folders.insert(locked, at: 0)
        let calls = Calls()
        calls.releases = .success([release("1111111", at: 1_200)])
        let updater = makeUpdater(try makeBuild(bundleURL: locked.appendingPathComponent("tncode.app")),
                              directory: folder.appendingPathComponent("updates"), calls: calls)
        await updater.check(manual: false)
        await updater.download(notify: false)
        XCTAssertEqual(updater.toasts?.toasts.count, 0, "Settings downloads without a toast.")

        updater.install()
        XCTAssertEqual(calls.quits, 0)
        XCTAssertNil(updater.pendingInstall)
        XCTAssertEqual(updater.state.status, .error)
        XCTAssertEqual(updater.state.errorContext, .install)
        XCTAssertEqual(updater.state.action, .install, "The install can be tried again.")
        XCTAssertEqual(updater.toasts?.toasts.first?.title, "Could not install update")
    }

    func testStartReportsAnUpdateThatDidNotApply() throws {
        let directory = try temporaryFolder()
        let marker = directory.appendingPathComponent("install.json")
        try Data(#"{"version":"2026.12.08-1111111"}"#.utf8).write(to: marker)
        let updater = makeUpdater(try makeBuild(), directory: directory, calls: Calls())
        updater.start()
        XCTAssertEqual(updater.state.notAppliedVersion?.description, "2026.12.08-1111111")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        let installed = try temporaryFolder()
        try Data(#"{"version":"2026.12.07-7b22839"}"#.utf8).write(to: installed.appendingPathComponent("install.json"))
        let current = makeUpdater(try makeBuild(), directory: installed, calls: Calls())
        current.start()
        XCTAssertNil(current.state.notAppliedVersion, "The app came back as the version it meant to install.")

        let disabled = makeUpdater(nil, directory: try temporaryFolder(), calls: Calls())
        disabled.start()
        XCTAssertEqual(disabled.state, .disabled)
    }

    // MARK: Installer and unpacking

    private func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(executable) \(arguments.joined(separator: " "))")
    }

    /// A process id that has already exited, standing in for the app that quit.
    private func exitedProcessID() throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        return process.processIdentifier
    }

    func testInstallerSwapsTheAppOrPutsTheOldOneBack() throws {
        let folder = try temporaryFolder()
        let work = folder.appendingPathComponent("updates", isDirectory: true)
        let target = folder.appendingPathComponent("Applications/tncode.app", isDirectory: true)
        let app = work.appendingPathComponent("2026.12.08-1111111/tncode.app", isDirectory: true)
        for (bundle, contents) in [(target, "old"), (app, "new")] {
            try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: bundle.appendingPathComponent("version"))
        }
        let version = try XCTUnwrap(AppVersion("2026.12.08-1111111"))

        let swap = try AppUpdateInstaller.launch(.init(app: app, target: target, version: version), work: work,
                                                 pid: exitedProcessID(), opener: "/usr/bin/true")
        swap.waitUntilExit()
        XCTAssertEqual(swap.terminationStatus, 0)
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("version"), encoding: .utf8), "new")
        XCTAssertFalse(FileManager.default.fileExists(atPath: app.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: work.appendingPathComponent("previous.app").path))

        // The new app is gone, so the move in fails and the installed app goes back where it was.
        let failed = try AppUpdateInstaller.launch(.init(app: app, target: target, version: version), work: work,
                                                   pid: exitedProcessID(), opener: "/usr/bin/true")
        failed.waitUntilExit()
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent("version"), encoding: .utf8), "new")
        XCTAssertTrue(FileManager.default.fileExists(atPath: work.appendingPathComponent(AppUpdateInstaller.logName).path))
    }

    func testUnpackAcceptsOnlyTheExpectedReleaseBuild() async throws {
        let folder = try temporaryFolder()
        let app = folder.appendingPathComponent("source/tncode.app", isDirectory: true)
        let executable = app.appendingPathComponent("Contents/MacOS/tncode")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: executable)
        let version = "2026.12.08-1111111"
        let info = Self.info(version: version, commit: "1111111" + String(repeating: "0", count: 33), time: 1_200)
        XCTAssertTrue((info as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true))
        try run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        let zip = folder.appendingPathComponent("tncode.zip")
        try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path])

        let running = try makeBuild()
        let unpacked = try await AppUpdateClient.unpackApp(zip: zip, into: folder.appendingPathComponent("a"), for: running,
                                                           version: XCTUnwrap(AppVersion(version)))
        XCTAssertEqual(unpacked.lastPathComponent, "tncode.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unpacked.appendingPathComponent("Contents/MacOS/tncode").path))

        do {
            _ = try await AppUpdateClient.unpackApp(zip: zip, into: folder.appendingPathComponent("b"), for: running,
                                                    version: XCTUnwrap(AppVersion("2026.12.09-2222222")))
            XCTFail("A release must hold the version it is named after.")
        } catch {
            XCTAssertEqual(error as? AppUpdateError, .invalidApp)
        }
    }
}

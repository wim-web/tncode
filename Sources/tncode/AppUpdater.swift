import AppKit
import Foundation

/// Checks GitHub for a newer release, downloads it, and replaces the running app with it on restart, like T3 Code's
/// desktop updater: a check 15 seconds after launch and every four hours, a download on request, and an install
/// that quits the app first.
@MainActor
final class AppUpdater: ObservableObject {
    /// The confirmation shown before the app quits to install.
    struct InstallRequest: Identifiable, Equatable {
        /// The window that asked, so only that one shows the dialog.
        enum Origin: Equatable { case workspace, aboutWindow }

        let id = UUID()
        let origin: Origin
        let title: String
    }

    /// The swap that runs once the app has quit.
    struct PendingInstall: Equatable {
        /// The unpacked new app.
        let app: URL
        /// The running app's bundle, replaced by `app`.
        let target: URL
        let version: AppVersion
    }

    /// T3 Code's AUTO_UPDATE_STARTUP_DELAY and AUTO_UPDATE_POLL_INTERVAL.
    static let startupDelay: Duration = .seconds(15)
    static let pollInterval: Duration = .seconds(4 * 60 * 60)

    @Published private(set) var state: AppUpdateState
    @Published var installRequest: InstallRequest?
    /// Where downloads, results and errors are announced.
    weak var toasts: ToastCenter?
    let build: AppBuild?
    private(set) var pendingInstall: PendingInstall?
    /// Holds downloads, the install marker and the installer's log.
    private let directory: URL
    private let client: AppUpdateClient
    private let quit: @MainActor () -> Void
    private var downloadedApp: URL?
    private var polling: Task<Void, Never>?

    /// `build` is nil where the app cannot update itself (a Dev build, tests); the updater then stays disabled.
    init(build: AppBuild?, directory: URL, client: AppUpdateClient = .live,
         quit: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }) {
        self.build = build
        self.directory = directory
        self.client = client
        self.quit = quit
        state = build == nil ? .disabled : AppUpdateState(status: .idle)
        countChanges(as: "AppUpdater change")
    }

    private var marker: URL { directory.appendingPathComponent("install.json") }

    /// Notes whether the last restart installed its update, clears old downloads, then checks after the startup
    /// delay and again every poll interval.
    func start() {
        guard build != nil, polling == nil else { return }
        readInstallMarker()
        let directory = directory
        polling = Task { [weak self] in
            await Task.detached(priority: .utility) { AppUpdater.removeDownloads(in: directory) }.value
            try? await Task.sleep(for: Self.startupDelay)
            // Holds the updater only while it checks, so the loop ends with it.
            while !Task.isCancelled, self != nil {
                await self?.check(manual: false)
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    /// Asks GitHub for releases newer than this build. A manual check reports a failure in a toast. While an update
    /// waits to download, a check only refreshes its changes; while one downloads or waits to install, none runs.
    func check(manual: Bool) async {
        guard let build, state.canCheck, state.action != .install else { return }
        let quiet = state.action == .download
        if !quiet {
            state.status = .checking
            state.message = nil
            state.errorContext = nil
        }
        do {
            let releases = try await client.releases()
            guard state.status == .checking || quiet else { return }
            if let offer = AppUpdateOffer(for: build, in: releases) {
                state.offer = offer
                if !quiet { state.status = .available }
            } else {
                state = AppUpdateState(status: .upToDate, notAppliedVersion: state.notAppliedVersion)
            }
        } catch {
            guard !quiet else { return }
            state.status = .error
            state.errorContext = .check
            state.message = ToastCenter.describe(error)
            if manual { toasts?.error(String(localized: "Could not check for updates"), error) }
        }
    }

    /// Downloads and unpacks the newest release. `notify` announces the finished download, as the sidebar does.
    func download(notify: Bool) async {
        guard let build, state.action == .download, let release = state.offer?.latest else { return }
        state.status = .downloading
        state.downloadPercent = 0
        state.errorContext = nil
        state.message = nil
        let folder = directory.appendingPathComponent(release.version.description, isDirectory: true)
        let zip = directory.appendingPathComponent("tncode-\(release.version.description).zip")
        let files = FileManager.default
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            try? files.removeItem(at: folder)
            let version = release.version
            try await client.download(release.downloadURL, zip) { fraction in
                Task { @MainActor [weak self] in self?.reportProgress(fraction, for: version) }
            }
            let app = try await client.unpack(zip, folder, build, release.version)
            try? files.removeItem(at: zip)
            downloadedApp = app
            state.status = .downloaded
            state.downloadedVersion = release.version
            state.downloadPercent = nil
            if notify {
                toasts?.add(.success, title: String(localized: "Update downloaded"),
                            description: String(localized: "Restart the app from the update button to install it."),
                            link: ToastLink(title: String(localized: "Read more"), url: release.pageURL))
            }
        } catch {
            try? files.removeItem(at: zip)
            try? files.removeItem(at: folder)
            state.status = .error
            state.errorContext = .download
            state.message = ToastCenter.describe(error)
            state.downloadPercent = nil
            toasts?.error(String(localized: "Could not download update"), error)
        }
    }

    private func reportProgress(_ fraction: Double, for version: AppVersion) {
        guard state.status == .downloading, state.availableVersion == version else { return }
        let percent = (min(1, max(0, fraction)) * 100).rounded(.down)
        if percent != state.downloadPercent { state.downloadPercent = percent }
    }

    /// Asks the window at `origin` to confirm the restart.
    func requestInstall(from origin: InstallRequest.Origin) {
        guard state.action == .install else { return }
        installRequest = InstallRequest(origin: origin, title: state.installConfirmationTitle)
    }

    /// Quits the app; `launchPendingInstall` swaps the bundle once the quit goes ahead. The marker lets the next
    /// launch tell whether the swap happened.
    func install() {
        guard let build, let app = downloadedApp, let version = state.downloadedVersion else { return }
        do {
            guard FileManager.default.fileExists(atPath: app.path) else { throw AppUpdateError.invalidApp }
            try Self.checkReplaceable(build.bundleURL)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(InstallMarker(version: version.description)).write(to: marker, options: .atomic)
        } catch {
            state.status = .error
            state.errorContext = .install
            state.message = ToastCenter.describe(error)
            toasts?.error(String(localized: "Could not install update"), error)
            return
        }
        pendingInstall = PendingInstall(app: app, target: build.bundleURL, version: version)
        quit()
    }

    /// The quit was called off (a draft could not be saved): a later quit must not install.
    func cancelPendingInstall() {
        guard pendingInstall != nil else { return }
        pendingInstall = nil
        try? FileManager.default.removeItem(at: marker)
    }

    /// Called as the app terminates: starts the helper that waits for this process to exit, puts the new app in
    /// place and opens it. If the helper cannot start, the marker stays and the next launch reports it.
    func launchPendingInstall(opener: String = "/usr/bin/open") {
        guard let pending = pendingInstall else { return }
        pendingInstall = nil
        _ = try? AppUpdateInstaller.launch(pending, work: directory, pid: getpid(), opener: opener)
    }

    /// A bundle the app can move aside: not run from App Translocation, in a folder this user can write.
    static func checkReplaceable(_ bundle: URL) throws {
        let folder = bundle.deletingLastPathComponent()
        guard !bundle.path.contains("/AppTranslocation/"), FileManager.default.isWritableFile(atPath: folder.path) else {
            throw AppUpdateError.cannotReplace(folder.path)
        }
    }

    private struct InstallMarker: Codable {
        let version: String
    }

    private func readInstallMarker() {
        guard let build, let data = try? Data(contentsOf: marker) else { return }
        try? FileManager.default.removeItem(at: marker)
        guard let expected = (try? JSONDecoder().decode(InstallMarker.self, from: data)).flatMap({ AppVersion($0.version) }),
              expected != build.version else { return }
        state.notAppliedVersion = expected
    }

    /// Clears unpacked apps and zips a quit or a finished install left behind; the installer's log stays.
    nonisolated static func removeDownloads(in directory: URL) {
        let files = FileManager.default
        guard let items = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent != AppUpdateInstaller.logName {
            try? files.removeItem(at: item)
        }
    }
}

enum AppUpdateError: LocalizedError, Equatable {
    case status(Int)
    case invalidApp
    case cannotReplace(String)

    var errorDescription: String? {
        switch self {
        case .status(let code): String(localized: "GitHub responded with status \(code).")
        case .invalidApp: String(localized: "The downloaded app is not a tncode release build.")
        case .cannotReplace(let folder): String(localized: "tncode cannot replace itself in \(folder).")
        }
    }
}

/// The network and file work of an update; tests stand in for it.
struct AppUpdateClient: Sendable {
    var releases: @Sendable () async throws -> [AppRelease]
    /// Downloads the first URL into the file at the second, reporting progress from 0 to 1.
    var download: @Sendable (URL, URL, @escaping @Sendable (Double) -> Void) async throws -> Void
    /// Unpacks the zip into the folder and returns the app inside, checked against the running build and the
    /// release's version.
    var unpack: @Sendable (URL, URL, AppBuild, AppVersion) async throws -> URL

    static let live = AppUpdateClient(releases: fetchReleases, download: downloadFile, unpack: unpackApp)

    /// The newest thirty releases, from GitHub's REST API without a token (60 requests an hour is plenty).
    static func fetchReleases() async throws -> [AppRelease] {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(AppBuild.repository)/releases?per_page=30")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("tncode", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        if let response = response as? HTTPURLResponse, response.statusCode != 200 {
            throw AppUpdateError.status(response.statusCode)
        }
        return try AppRelease.parse(data)
    }

    static func downloadFile(from url: URL, to destination: URL,
                             progress: @escaping @Sendable (Double) -> Void) async throws {
        try await AppUpdateDownload(destination: destination, progress: progress).run(url)
    }

    /// Unzips the release, checks it is a release build of this app at the expected version with a valid signature,
    /// and clears the quarantine flag so Gatekeeper lets the new app open.
    static func unpackApp(zip: URL, into folder: URL, for build: AppBuild, version: AppVersion) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await command("/usr/bin/ditto", ["-x", "-k", zip.path, folder.path])
        let app = folder.appendingPathComponent("tncode.app", isDirectory: true)
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any],
              let unpacked = AppBuild(info: info, bundleURL: app),
              unpacked.bundleIdentifier == build.bundleIdentifier, unpacked.version == version else {
            throw AppUpdateError.invalidApp
        }
        try await command("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        try? await command("/usr/bin/xattr", ["-dr", "com.apple.quarantine", app.path])
        return app
    }

    private static func command(_ path: String, _ arguments: [String]) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let capture = try await WorkspaceCommand.capture(process, outputLimit: 16 * 1024)
        guard capture.exitedNormally, capture.status == 0 else {
            let detail = capture.errorMessage
            throw WorkspaceError(detail.isEmpty ? "\(URL(fileURLWithPath: path).lastPathComponent) failed." : detail)
        }
    }
}

/// One download with progress: URLSession's async API reports none.
private final class AppUpdateDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let progress: @Sendable (Double) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?
    private var reportedPercent = -1

    init(destination: URL, progress: @escaping @Sendable (Double) -> Void) {
        self.destination = destination
        self.progress = progress
    }

    func run(_ url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.continuation = continuation
            let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
            session.downloadTask(with: url).resume()
            session.finishTasksAndInvalidate()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let percent = Int(totalBytesWritten * 100 / totalBytesExpectedToWrite)
        guard percent != reportedPercent else { return }
        reportedPercent = percent
        progress(Double(percent) / 100)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            if let response = downloadTask.response as? HTTPURLResponse, response.statusCode != 200 {
                throw AppUpdateError.status(response.statusCode)
            }
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            failure = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error ?? failure {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
        continuation = nil
    }
}

/// The helper that replaces the app after it quits. It runs as its own process, so it outlives the app.
enum AppUpdateInstaller {
    static let logName = "install.log"

    /// `$1` the app's process, `$2` its bundle, `$3` the new app, `$4` a folder on the same disk, `$5` the command
    /// that opens the result. Waits up to a minute for the app to exit, moves the old bundle aside, moves the new
    /// one in (or the old one back when that fails), opens whichever is in place, then deletes the old bundle.
    static let script = """
        pid=$1 target=$2 app=$3 work=$4 opener=$5
        tries=0
        while kill -0 "$pid" 2>/dev/null; do
          tries=$((tries + 1))
          [ "$tries" -le 600 ] || exit 1
          sleep 0.1
        done
        previous="$work/previous.app"
        rm -rf "$previous"
        if mv "$target" "$previous"; then
          mv "$app" "$target" || mv "$previous" "$target"
        fi
        "$opener" "$target"
        rm -rf "$previous"
        """

    /// Starts the helper with its output in `work/install.log`.
    @discardableResult
    static func launch(_ pending: AppUpdater.PendingInstall, work: URL, pid: Int32,
                       opener: String = "/usr/bin/open") throws -> Process {
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let log = work.appendingPathComponent(logName)
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let output = try FileHandle(forWritingTo: log)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "tncode-update", String(pid), pending.target.path, pending.app.path,
                             work.path, opener]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        try process.run()
        return process
    }
}

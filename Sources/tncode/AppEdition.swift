import Darwin
import Foundation

/// Which build this is. `build-app.sh --dev` writes a Dev build's keys into Info.plist so it runs beside the
/// release app: its own bundle ID, data folder and link scheme, like T3 Code's Dev build.
struct AppEdition: Equatable, Sendable {
    /// What a Dev build copies from the release app at the first launch of each build.
    struct Seed: Equatable, Sendable {
        let dataFolder: String
        let bundleIdentifier: String
        let buildID: String
    }

    /// A release build, or a Dev build from `build-app.sh --dev`, which marks itself with T3 Code's Dev artwork.
    enum Stage: Sendable {
        case release, dev
    }

    static let releaseDataFolder = ".tncode"
    static let releaseLinkScheme = "tncode"
    static let current = AppEdition(info: Bundle.main.infoDictionary ?? [:])

    /// The data folder's name in the home folder.
    let dataFolder: String
    let linkScheme: String
    let seed: Seed?
    let stage: Stage

    init(info: [String: Any]) {
        stage = (info["TNCodeStage"] as? String)?.lowercased() == "dev" ? .dev : .release
        dataFolder = Self.folderName(info["TNCodeDataFolder"]) ?? Self.releaseDataFolder
        let urlTypes = info["CFBundleURLTypes"] as? [[String: Any]]
        let scheme = (urlTypes?.first?["CFBundleURLSchemes"] as? [String])?.first?.lowercased()
        linkScheme = scheme.flatMap { $0.isEmpty ? nil : $0 } ?? Self.releaseLinkScheme
        let seed = info["TNCodeSeed"] as? [String: Any]
        if let folder = Self.folderName(seed?["DataFolder"]), folder != dataFolder,
           let bundle = seed?["BundleIdentifier"] as? String, !bundle.isEmpty,
           let build = seed?["BuildID"] as? String, !build.isEmpty {
            self.seed = Seed(dataFolder: folder, bundleIdentifier: bundle, buildID: build)
        } else {
            self.seed = nil
        }
    }

    private static func folderName(_ value: Any?) -> String? {
        guard let name = value as? String, !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            return nil
        }
        return name
    }
}

/// Gives a Dev build a fresh copy of the release app's threads and settings at the first launch of each build,
/// so a change can be tried on real data while the release app stays open. The Dev build's own changes last
/// until the next build.
enum AppEditionSeed {
    /// Copied from the release data folder. Worktrees stay where they are, so both apps open the same checkouts.
    /// Pending GitHub comments stay behind so the Dev build never posts them a second time.
    static let items = [WorkspaceStore.indexName, WorkspaceStore.previousIndexName, "sessions", "scratch", "pi-config"]
    static let marker = ".seeded-build"

    /// Copies the release data into `root` unless this build already did or a Dev app holds `root`.
    /// Returns whether it copied.
    @discardableResult
    static func refresh(root: URL, from source: URL, seed: AppEdition.Seed,
                        defaults: UserDefaults = .standard, bundleIdentifier: String?) throws -> Bool {
        let files = FileManager.default
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockFile = root.appendingPathComponent(".lock")
        let lock = Darwin.open(lockFile.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard lock >= 0 else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: lockFile.path]) }
        defer { Darwin.close(lock) }
        // A running Dev app keeps the data it has.
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return false }

        let markerFile = root.appendingPathComponent(marker)
        if let done = try? String(contentsOf: markerFile, encoding: .utf8), done == seed.buildID { return false }

        for item in items {
            let target = root.appendingPathComponent(item)
            if (try? target.checkResourceIsReachable()) == true || isSymbolicLink(target) {
                try files.removeItem(at: target)
            }
            let original = source.appendingPathComponent(item)
            if (try? original.checkResourceIsReachable()) == true {
                try files.copyItem(at: original, to: target)
            }
        }
        // Projects without a folder live in the data folder's scratch; point them at the copies.
        let fromScratch = source.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent("scratch").path + "/"
        let toScratch = root.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent("scratch").path + "/"
        for name in [WorkspaceStore.indexName, WorkspaceStore.previousIndexName] {
            let index = root.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: index),
                  var workspace = try? JSONDecoder().decode(Workspace.self, from: data) else { continue }
            var changed = workspace.automationTasks != nil || workspace.delegatedTasks != nil
            workspace.automationTasks = nil
            workspace.delegatedTasks = nil
            for position in workspace.projects.indices {
                if workspace.projects[position].path.hasPrefix(fromScratch) {
                    workspace.projects[position].path = toScratch + workspace.projects[position].path.dropFirst(fromScratch.count)
                    changed = true
                }
                for thread in workspace.projects[position].conversations.indices {
                    let conversation = workspace.projects[position].conversations[thread]
                    guard conversation.pullRequestWatches != nil || conversation.pullRequestWakes != nil ||
                          conversation.pullRequestLinks.contains(where: { $0.pendingAutomaticWatch != nil }) ||
                          conversation.automationRun != nil else { continue }
                    if var run = conversation.automationRun,
                       ![.finished, .failed, .declined].contains(run.stage) {
                        run.stage = .failed
                        run.failure = String(localized: "This run belongs to the original workspace.")
                        workspace.projects[position].conversations[thread].automationRun = run
                    }
                    workspace.projects[position].conversations[thread].clearPendingPullRequestWatches()
                    workspace.projects[position].conversations[thread].pullRequestWatches = nil
                    workspace.projects[position].conversations[thread].pullRequestWakes = nil
                    changed = true
                }
            }
            guard changed else { continue }
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            try encoder.encode(workspace).write(to: index, options: .atomic)
        }

        if let bundleIdentifier, bundleIdentifier != seed.bundleIdentifier {
            if let settings = defaults.persistentDomain(forName: seed.bundleIdentifier) {
                defaults.setPersistentDomain(settings, forName: bundleIdentifier)
            } else {
                defaults.removePersistentDomain(forName: bundleIdentifier)
            }
        }
        try Data(seed.buildID.utf8).write(to: markerFile, options: .atomic)
        return true
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }
}

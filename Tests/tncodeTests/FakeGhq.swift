import Foundation
@testable import tncode

/// scripts/fixtures/ghq/ghq, a stand-in for ghq that keeps checkouts under `root` and answers `root`, `list` and
/// `get`. `get` clones `source` with git; with `hang`, it marks the target as started and waits until it is stopped,
/// removing the target on SIGTERM as git clone does.
struct FakeGhq {
    static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "scripts/fixtures/ghq/ghq")

    let root: URL
    let environment: [String: String]

    var client: GhqClient { GhqClient(executable: Self.script, environment: environment) }

    init(in directory: URL, source: URL?, hang: Bool = false) throws {
        root = directory.appendingPathComponent("ghq-root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["PATH"] = "/usr/bin:/bin"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["FAKE_GHQ_ROOT"] = root.path
        environment["FAKE_GHQ_SOURCE"] = source?.path ?? ""
        environment["FAKE_GHQ_HANG"] = hang ? "1" : ""
        self.environment = environment
    }

    func folder(_ relativePath: String) -> URL {
        root.appendingPathComponent(relativePath, isDirectory: true)
    }
}

extension GitWorkspace {
    /// An empty repository for a test: `git init` in a new folder `name` under `parent`.
    static func createRepository(named name: String, in parent: URL) async throws -> URL {
        let folder = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try await GitWorkspace(path: folder.path).run(["init", "--quiet", "--template="])
        return folder
    }
}

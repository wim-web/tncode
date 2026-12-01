import Darwin
import Foundation

/// The environment of the user's login shell, read once per launch. An app opened from Finder gets launchd's short
/// PATH, without what the shell profile adds (Homebrew, aqua, mise and their settings), so ghq runs with this one.
enum LoginShellEnvironment {
    private static let marker = "__TNCODE_ENV__"
    private static let loaded = Task.detached(priority: .userInitiated) { await read() }

    static func current() async -> [String: String] { await loaded.value }

    /// The environment once it has been read, for helpers that start synchronously (agents' programs); until then
    /// the app's own with the usual install folders on PATH. The app reads it at launch with `load()`.
    @MainActor private(set) static var available: [String: String] = fallback
    @MainActor static func load() async {
        available = await current()
    }

    private static var fallback: [String: String] {
        var fallback = ProcessInfo.processInfo.environment
        let standardPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        fallback["PATH"] = [fallback["PATH"], standardPaths].compactMap { $0 }.joined(separator: ":")
        return fallback
    }

    private static func read() async -> [String: String] {
        let fallback = fallback
        let configured = ProcessInfo.processInfo.environment["SHELL"]
            ?? getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_shell) }
        guard let shell = configured, shell.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: shell) else {
            return fallback
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        // Interactive too: profiles often set PATH only for interactive shells. The markers skip anything they print.
        process.arguments = ["-l", "-i", "-c", "printf '%s' \(marker); /usr/bin/env -0; printf '%s' \(marker)"]
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        guard let result = try? await WorkspaceCommand.capture(process, outputLimit: 1024 * 1024, timeout: .seconds(10),
                                                               cancelOnTaskCancellation: true),
              var environment = parse(result.output.bytes), environment["PATH"]?.isEmpty == false else {
            return fallback
        }
        for key in ["PWD", "OLDPWD", "SHLVL", "_"] { environment.removeValue(forKey: key) }
        return environment
    }

    /// The `KEY=value` entries `env -0` printed between the two markers.
    static func parse(_ output: Data) -> [String: String]? {
        let marker = Data(marker.utf8)
        guard let start = output.range(of: marker),
              let end = output.range(of: marker, options: .backwards, in: start.upperBound..<output.endIndex)
        else { return nil }
        var environment: [String: String] = [:]
        for entry in output[start.upperBound..<end.lowerBound].split(separator: 0) {
            let line = String(decoding: entry, as: UTF8.self)
            guard let equals = line.firstIndex(of: "="), equals != line.startIndex else { continue }
            environment[String(line[..<equals])] = String(line[line.index(after: equals)...])
        }
        return environment
    }
}

/// A repository address that `ghq get` clones: an https, http, ssh or git URL, or an scp-style `user@host:path`.
struct GhqRemote: Hashable, Sendable {
    /// What is handed to `ghq get`.
    let argument: String
    /// Where ghq keeps it under its root: `host/owner/repo`.
    let relativePath: String

    var name: String { relativePath.split(separator: "/").last.map(String.init) ?? relativePath }

    /// The address in `input`, or nil when the text is not one (it is then a search).
    static func parse(_ input: String) throws -> GhqRemote? {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !address.contains(where: \.isWhitespace),
              !address.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let host: String
        let path: String
        if address.contains("://") {
            guard let url = URLComponents(string: address), let scheme = url.scheme?.lowercased(),
                  ["git", "http", "https", "ssh"].contains(scheme), let urlHost = url.host, !urlHost.isEmpty
            else { throw WorkspaceError("Enter an https, ssh or git URL.") }
            guard url.password == nil else {
                throw WorkspaceError("Remove the password from the URL and use your Git credentials.")
            }
            host = urlHost
            path = url.path
        } else {
            // Git's scp-style address: git@github.com:owner/repo.git. A colon in a search needs a user or a dotted host.
            guard let colon = address.firstIndex(of: ":"), colon != address.startIndex else { return nil }
            let login = address[..<colon]
            let urlHost = login.split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            guard login.contains("@") || urlHost.contains("."), !urlHost.isEmpty, !login.contains("/") else { return nil }
            host = urlHost
            path = String(address[address.index(after: colon)...])
        }
        var components = path.split(separator: "/").map(String.init)
        if let last = components.last, last.hasSuffix(".git") { components[components.count - 1] = String(last.dropLast(4)) }
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw WorkspaceError("Enter the repository's URL, such as https://github.com/owner/repo.")
        }
        return GhqRemote(argument: address, relativePath: ([host] + components).joined(separator: "/"))
    }
}

/// A checkout under a ghq root, as `ghq list --full-path` names it.
struct GhqRepository: Hashable, Sendable, Identifiable {
    let path: String
    /// `host/owner/repo` under its root.
    let relativePath: String
    /// The folder a project registered from it would have, with symbolic links resolved.
    let resolvedPath: String

    var id: String { path }
    var name: String { relativePath.split(separator: "/").last.map(String.init) ?? relativePath }
    /// The part before the name: `github.com/owner`.
    var location: String {
        guard let slash = relativePath.lastIndex(of: "/") else { return "" }
        return String(relativePath[..<slash])
    }
}

/// What ghq has: its primary root, where `ghq get` clones, and every repository under its roots, sorted by name.
struct GhqCatalog: Sendable, Equatable {
    let root: String
    let repositories: [GhqRepository]

    init(root: String, roots: [String], paths: [String]) {
        self.root = root
        let roots = (roots + [root]).map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
            .sorted { $0.count > $1.count }
        repositories = paths.map { path in
            let root = roots.first { path.hasPrefix($0 + "/") }
            let relative = root.map { String(path.dropFirst($0.count + 1)) } ?? path
            let resolved = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
            return GhqRepository(path: path, relativePath: relative, resolvedPath: resolved)
        }
        .sorted {
            let left = $0.name.lowercased(), right = $1.name.lowercased()
            return left == right ? $0.relativePath < $1.relativePath : left < right
        }
    }

    func repository(for remote: GhqRemote) -> GhqRepository? {
        repositories.first { $0.relativePath.caseInsensitiveCompare(remote.relativePath) == .orderedSame }
    }

    /// The folder `ghq get` makes for `remote`, or the one it already has.
    func destination(of remote: GhqRemote) -> String {
        repository(for: remote)?.path ?? root + "/" + remote.relativePath
    }
}

/// Runs the user's ghq.
struct GhqClient: Sendable {
    let executable: URL
    let environment: [String: String]

    enum Failure: LocalizedError, Equatable {
        case notInstalled
        case failed(String)
        case missingRepository(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled: String(localized: "ghq was not found. Install ghq, or choose a folder with Browse.")
            case .failed(let message): message
            case .missingRepository(let path): String(localized: "ghq get finished, but ghq list does not show \(path).")
            }
        }
    }

    /// ghq on the login shell's PATH, or nil when it is not installed. UI verification sets TNCODE_TEST_GHQ to a
    /// stand-in, run with the app's own environment, so it never touches the user's ghq.
    static func standard() async -> GhqClient? {
        let environment = ProcessInfo.processInfo.environment
        if let stand = environment["TNCODE_TEST_GHQ"], stand.hasPrefix("/") {
            return GhqClient(executable: URL(fileURLWithPath: stand), environment: environment)
        }
        return GhqClient(environment: await LoginShellEnvironment.current())
    }

    init(executable: URL, environment: [String: String]) {
        self.executable = executable
        self.environment = environment
    }

    init?(environment: [String: String]) {
        let found = (environment["PATH"] ?? "").split(separator: ":").lazy
            .filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: String($0), isDirectory: true).appendingPathComponent("ghq") }
            .first {
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: $0.path, isDirectory: &isDirectory) && !isDirectory.boolValue
                    && FileManager.default.isExecutableFile(atPath: $0.path)
            }
        guard let found else { return nil }
        self.init(executable: found, environment: environment)
    }

    func catalog() async throws -> GhqCatalog {
        async let primary = run(["root"], timeout: .seconds(20))
        async let roots = run(["root", "--all"], timeout: .seconds(20))
        async let paths = run(["list", "--full-path"], timeout: .seconds(60))
        let (root, all, list) = try await (primary, roots, paths)
        guard let main = lines(root).first else { throw Failure.failed(String(localized: "ghq root printed no folder.")) }
        return GhqCatalog(root: main, roots: lines(all), paths: lines(list))
    }

    /// Clones `remote` with `ghq get`, or finds it when ghq already has it, and returns its folder.
    func get(_ remote: GhqRemote) async throws -> URL {
        let before = try await catalog()
        if let existing = before.repository(for: remote) { return URL(fileURLWithPath: existing.path, isDirectory: true) }
        // No timeout: a large clone takes as long as it takes, and Escape stops it.
        _ = try await run(["get", remote.argument], timeout: nil)
        let after = try await catalog()
        let known = Set(before.repositories.map(\.path))
        let added = after.repositories.filter { !known.contains($0.path) }
        guard let cloned = after.repository(for: remote) ?? (added.count == 1 ? added.first : nil) else {
            throw Failure.missingRepository(remote.relativePath)
        }
        return URL(fileURLWithPath: cloned.path, isDirectory: true)
    }

    private func run(_ arguments: [String], timeout: DispatchTimeInterval?) async throws -> String {
        var childEnvironment = environment
        for key in ["GIT_DIR", "GIT_WORK_TREE", "GIT_COMMON_DIR", "GIT_PREFIX", "GIT_INDEX_FILE"] {
            childEnvironment.removeValue(forKey: key)
        }
        childEnvironment["GIT_TERMINAL_PROMPT"] = "0"
        childEnvironment["GCM_INTERACTIVE"] = "never"
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = childEnvironment
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        // SIGTERM, not SIGKILL, so git clone removes the folder it was filling before it exits.
        let result = try await WorkspaceCommand.capture(process, outputLimit: 8 * 1024 * 1024, timeout: timeout,
                                                        cancelOnTaskCancellation: true, cancelSignal: SIGTERM)
        try Task.checkCancellation()
        guard result.exitedNormally, result.status == 0 else {
            let message = lines(result.errorMessage).suffix(4).joined(separator: "\n")
            throw Failure.failed(message.isEmpty
                ? String(localized: "ghq \(arguments[0]) failed with status \(result.status).") : message)
        }
        return String(decoding: result.output.bytes, as: UTF8.self)
    }

    private func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}

import Darwin
import Foundation

/// Reads the user's interactive login environment once per launch, including when Finder started the app.
enum LoginShellEnvironment {
    private static let marker = "__TNCODE_ENV__"
    private static let standardPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin",
                                        "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    private static let loaded = Task.detached(priority: .userInitiated) {
        await read(inherited: ProcessInfo.processInfo.environment)
    }

    static func preload() { _ = loaded }

    static func current() async -> [String: String] { await loaded.value }

    /// aqua's proxy uses its global configuration to resolve commands found on PATH.
    static func applyingToolSettings(from shell: [String: String], to base: [String: String]) -> [String: String] {
        var environment = base
        for key in ["PATH", "AQUA_GLOBAL_CONFIG"] {
            if let value = shell[key] { environment[key] = value }
        }
        return environment
    }

    static func commandEnvironment() async -> [String: String] {
        applyingToolSettings(from: await current(), to: ProcessInfo.processInfo.environment)
    }

    /// The workspace waits for load() before exposing actions that start helpers synchronously.
    @MainActor private(set) static var available = includingSearchPaths(in: ProcessInfo.processInfo.environment)

    @MainActor static func load() async {
        available = await current()
    }

    private static func includingSearchPaths(in environment: [String: String],
                                             inheritedPath: String? = nil) -> [String: String] {
        let directories = [environment["PATH"], inheritedPath].compactMap { $0 }
            .flatMap { $0.split(separator: ":").map(String.init) } + standardPaths
        var seen: Set<String> = []
        var result = environment
        result["PATH"] = directories.filter { $0.hasPrefix("/") && seen.insert($0).inserted }
            .joined(separator: ":")
        return result
    }

    static func read(inherited: [String: String], timeout: Duration = .seconds(10)) async -> [String: String] {
        let configured = inherited["SHELL"]
            ?? getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_shell) }
        guard let shell = configured, shell.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: shell) else {
            return includingSearchPaths(in: inherited)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        // Interactive too: profiles often set PATH only for interactive shells. Ignore their startup output.
        process.arguments = ["-l", "-i", "-c", "printf '%s' \(marker); /usr/bin/env -0; printf '%s' \(marker)"]
        process.environment = inherited
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        let (results, completion) = AsyncStream<WorkspaceCommand.Capture>.makeStream()
        let capture = Task {
            if let result = try? await WorkspaceCommand.capture(process, outputLimit: 1024 * 1024,
                                                                cancelOnTaskCancellation: true) {
                completion.yield(result)
            }
            completion.finish()
        }
        // A detached program from the profile can keep a pipe open even after the shell's group is killed.
        let deadline = Task {
            try await Task.sleep(for: timeout)
            completion.finish()
        }
        defer {
            deadline.cancel()
            capture.cancel()
        }
        var iterator = results.makeAsyncIterator()
        guard let result = await iterator.next(), result.exitedNormally, result.status == 0,
              !result.output.truncated, var environment = parse(result.output.bytes),
              environment["PATH"]?.isEmpty == false else {
            return includingSearchPaths(in: inherited)
        }
        for key in ["PWD", "OLDPWD", "SHLVL", "_"] { environment.removeValue(forKey: key) }
        return includingSearchPaths(in: environment, inheritedPath: inherited["PATH"])
    }

    /// The KEY=value entries that env -0 printed between the two markers.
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

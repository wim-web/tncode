import Foundation

/// What `tailscale status --json` says about this Mac (ipnstate.Status).
struct TailscaleStatus: Equatable {
    /// Signed in and connected.
    var isRunning = false
    /// This Mac's name on the tailnet, as in its HTTPS address.
    var dnsName: String?
    /// Whether the tailnet issues HTTPS certificates for that name (Admin console → DNS → HTTPS Certificates).
    var hasCertificate = false

    init(isRunning: Bool = false, dnsName: String? = nil, hasCertificate: Bool = false) {
        self.isRunning = isRunning
        self.dnsName = dnsName
        self.hasCertificate = hasCertificate
    }

    init?(json: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return nil }
        isRunning = root["BackendState"] as? String == "Running"
        // "It ends with a dot."
        let name = ((root["Self"] as? [String: Any])?["DNSName"] as? String)?
            .trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        dnsName = name?.isEmpty == false ? name : nil
        let certificates = (root["CertDomains"] as? [String] ?? []).map { $0.lowercased() }
        hasCertificate = dnsName.map(certificates.contains) ?? false
    }
}

/// What `tailscale serve status --json` prints (ipn.ServeConfig): the ports in use, and the ones that only pass "/"
/// on to a local address inside the tailnet.
struct TailscaleServeConfig: Equatable {
    var usedPorts: Set<Int> = []
    /// A port's local target, when all it does is proxy "/" there and Funnel does not open it to the internet.
    var proxies: [Int: String] = [:]

    init(usedPorts: Set<Int> = [], proxies: [Int: String] = [:]) {
        self.usedPorts = usedPorts
        self.proxies = proxies
    }

    init?(json: Data) {
        guard let parsed = try? JSONSerialization.jsonObject(with: json, options: .fragmentsAllowed) else { return nil }
        if parsed is NSNull { return }
        guard let root = parsed as? [String: Any] else { return nil }
        var mounts: [Int: [String?]] = [:]
        var open: Set<Int> = []
        func read(_ config: [String: Any], background: Bool) {
            for port in (config["TCP"] as? [String: Any] ?? [:]).keys {
                if let port = Int(port) { usedPorts.insert(port) }
            }
            for (address, allowed) in config["AllowFunnel"] as? [String: Any] ?? [:] where allowed as? Bool == true {
                if let port = Self.port(of: address) { open.insert(port) }
            }
            for (address, server) in config["Web"] as? [String: Any] ?? [:] {
                guard let port = Self.port(of: address) else { continue }
                usedPorts.insert(port)
                let handlers = (server as? [String: Any])?["Handlers"] as? [String: Any] ?? [:]
                let root = handlers.count == 1 ? (handlers["/"] as? [String: Any])?["Proxy"] as? String : nil
                // A `tailscale serve` left running in a terminal is someone else's, whatever it serves.
                mounts[port, default: []].append(background ? root : nil)
            }
        }
        read(root, background: true)
        for session in (root["Foreground"] as? [String: Any] ?? [:]).values {
            if let config = session as? [String: Any] { read(config, background: false) }
        }
        for (port, targets) in mounts where targets.count == 1 && !open.contains(port) {
            if let target = targets[0] { proxies[port] = target }
        }
    }

    private static func port(of address: String) -> Int? {
        address.split(separator: ":").last.flatMap { Int($0) }
    }

    /// The HTTPS port to serve `target` on: the one that already does, else the first free one. Nil when every
    /// candidate serves something else, which is never replaced.
    func port(for target: String) -> Int? {
        TailscaleCLI.httpsPorts.first { proxies[$0] == target } ?? TailscaleCLI.httpsPorts.first { !usedPorts.contains($0) }
    }
}

/// The `tailscale` command, which sets up `tailscale serve`: HTTPS inside the tailnet, passed on to tncode's server
/// on loopback.
struct TailscaleCLI: Sendable {
    struct Output: Sendable {
        let status: Int32
        let output: Data
        let error: String
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// 443 gives the plain address. The others are tried when 443 already serves something else.
    static let httpsPorts = [443, 8443, 10000]
    static let locations = ["/usr/local/bin/tailscale", "/opt/homebrew/bin/tailscale",
                            "/Applications/Tailscale.app/Contents/MacOS/Tailscale"]

    let run: @Sendable ([String]) async throws -> Output

    init(run: @escaping @Sendable ([String]) async throws -> Output) {
        self.run = run
    }

    /// The installed command, or nil when Tailscale is not on this Mac.
    init?(searchPath: String?, files: FileManager = .default) {
        let onPath = (searchPath ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/tailscale" }
        guard let path = (onPath + Self.locations).first(where: { files.isExecutableFile(atPath: $0) }) else { return nil }
        let executable = URL(fileURLWithPath: path)
        let home = files.homeDirectoryForCurrentUser
        self.init { arguments in
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.currentDirectoryURL = home
            // `serve` can wait for an answer in the browser; nothing here does.
            let result = try await WorkspaceCommand.capture(process, outputLimit: 4 * 1024 * 1024, timeout: .seconds(20))
            return Output(status: result.exitedNormally ? result.status : -1, output: result.output.bytes,
                          error: result.errorMessage)
        }
    }

    static func target(port: Int) -> String { "http://127.0.0.1:\(port)" }

    func status() async throws -> TailscaleStatus {
        guard let status = TailscaleStatus(json: try await output(["status", "--json"])) else {
            throw Failure(message: String(localized: "Tailscale’s status could not be read."))
        }
        return status
    }

    func serveConfig() async throws -> TailscaleServeConfig {
        guard let config = TailscaleServeConfig(json: try await output(["serve", "status", "--json"])) else {
            throw Failure(message: String(localized: "Tailscale’s Serve configuration could not be read."))
        }
        return config
    }

    /// Serves the local port over HTTPS inside the tailnet. `--bg` keeps it after this command exits.
    func serve(httpsPort: Int, localPort: Int) async throws {
        _ = try await output(["serve", "--bg", "--yes", "--https=\(httpsPort)", Self.target(port: localPort)])
    }

    func stopServing(httpsPort: Int) async throws {
        _ = try await output(["serve", "--yes", "--https=\(httpsPort)", "off"])
    }

    private func output(_ arguments: [String]) async throws -> Data {
        let result = try await run(arguments)
        guard result.status == 0 else {
            let detail = result.error.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            throw Failure(message: detail.isEmpty
                ? String(localized: "tailscale \(arguments[0]) failed with status \(Int(result.status)).") : detail)
        }
        return result.output
    }
}

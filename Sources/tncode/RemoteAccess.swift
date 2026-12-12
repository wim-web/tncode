import Combine
import Darwin
import Foundation

/// A phone or browser paired with this Mac (Settings → Remote access).
struct RemoteDevice: Codable, Equatable, Identifiable {
    let id: String
    var name: String
    /// SHA-256 of the token in the device's cookie. The token itself never reaches the app.
    let tokenHash: String
    /// The Tailscale account the device paired from. Its requests must keep coming from that account.
    let login: String
    var pairedAt: Date
    var lastSeenAt: Date?
}

/// remote-access.json in the data folder. It is not among the files a Dev build copies from the release app, so a
/// Dev build starts with remote access off and no devices.
struct RemoteAccessSettings: Codable, Equatable {
    /// The `tailscale serve` entry this app made, so the next launch can tell it from someone else's.
    struct Served: Codable, Equatable {
        let httpsPort: Int
        let localPort: Int
    }

    var enabled = false
    /// The loopback port the server listens on. It stays the same between launches so that a `tailscale serve` entry
    /// left by a crash still leads to this app.
    var port: Int?
    var served: Served?
    var devices: [RemoteDevice] = []

    init() {}

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try fields.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        port = try fields.decodeIfPresent(Int.self, forKey: .port)
        served = try fields.decodeIfPresent(Served.self, forKey: .served)
        devices = try fields.decodeIfPresent([RemoteDevice].self, forKey: .devices) ?? []
    }
}

struct RemoteAccessStore {
    static let fileName = "remote-access.json"
    let file: URL

    init(root: URL) {
        file = root.appendingPathComponent(Self.fileName)
    }

    func load() -> RemoteAccessSettings {
        guard let data = try? Data(contentsOf: file),
              let settings = try? JSONDecoder().decode(RemoteAccessSettings.self, from: data) else { return .init() }
        return settings
    }

    /// Replaces the file, readable only by the user: it names the paired devices and their Tailscale accounts.
    func save(_ settings: RemoteAccessSettings) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        let data = try encoder.encode(settings)
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temporary = folder.appendingPathComponent(".\(Self.fileName)-\(UUID().uuidString)")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: file.path]) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, file.path) == 0 else { throw POSIXError(.EIO) }
        } catch {
            unlink(temporary.path)
            throw error
        }
    }
}

/// Why the address can't be reached yet. Each case has one thing the user can do about it.
enum RemoteAccessProblem: Equatable {
    case tailscaleMissing
    case tailscaleStopped
    case httpsDisabled
    case portsTaken
    case tailscaleFailed(String)
    case serverFailed(String)

    var message: String {
        switch self {
        case .tailscaleMissing:
            String(localized: "Tailscale is not installed on this Mac. Install it, sign in, then try again.")
        case .tailscaleStopped:
            String(localized: "Tailscale is not connected. Connect it from the menu bar, then try again.")
        case .httpsDisabled:
            String(localized: "Your tailnet does not issue HTTPS certificates yet. Enable HTTPS Certificates on the DNS page of the Tailscale admin console, then try again.")
        case .portsTaken:
            String(localized: "Tailscale Serve already uses ports 443, 8443 and 10000 on this Mac. tncode does not replace them. Free one, then try again.")
        case .tailscaleFailed(let detail):
            String(localized: "Tailscale Serve could not be set up: \(detail)")
        case .serverFailed(let detail):
            String(localized: "The remote access server could not start: \(detail)")
        }
    }
}

enum RemoteAccessState: Equatable {
    case off
    case starting
    /// Devices on the tailnet reach the app at this address.
    case ready(URL)
    case problem(RemoteAccessProblem)
}

/// A code that pairs one device, shown in Settings until it is used or its time is up.
struct RemotePairing: Equatable {
    static let lifetime: TimeInterval = 300
    let code: String
    let expiresAt: Date

    /// "1234 5678".
    var display: String { "\(code.prefix(4)) \(code.dropFirst(4))" }

    static func newCode() -> String {
        var generator = SystemRandomNumberGenerator()
        return String(format: "%08d", Int.random(in: 0..<100_000_000, using: &generator))
    }
}

// MARK: - The server process

/// What the remote access server (Remote/src/host) reports, a line each.
enum RemoteServerEvent: Decodable, Equatable {
    struct Paired: Decodable, Equatable {
        let id: String
        let tokenHash: String
        let login: String
        let name: String
    }

    case listening(port: Int)
    case failed(code: String, message: String)
    case paired(Paired)
    case pairingEnded(reason: String)
    case unpaired(id: String)
    case seen(id: String)
    case clients(Int)
    case watch(UUID)
    case unwatch(UUID)
    case image(RemoteImageRequest)
    case preview(RemotePreviewRequest)
    /// A paired device asks for something in a thread; `id` names the request in the app's answer.
    case send(id: String, threadID: UUID, text: String, attachments: [RemoteUpload])
    case stop(id: String, threadID: UUID)
    case approval(id: String, threadID: UUID, approvalID: String, approve: Bool)
    /// A paired device starts a thread with its first message, in a project or without one, on the model it chose
    /// in the picker if it chose one, and where it chose to start it if it chose that.
    case create(id: String, projectID: UUID?, text: String, attachments: [RemoteUpload], model: RemoteModelChoice? = nil,
                workspace: RemoteWorkspaceChoice? = nil)
    /// A paired device opened a thread's model picker, or chose something in it.
    case model(id: String, threadID: UUID, change: RemoteModelChange?)
    /// The same for a thread it is about to start: `choice` is what it chose so far, which only the device keeps.
    case draftModel(id: String, projectID: UUID?, choice: RemoteModelChoice?, change: RemoteModelChange?)
    /// A paired device asks where a thread it is about to start in a project can start.
    case draftWorkspace(id: String, projectID: UUID)
    /// A paired device opened a thread's permissions, or picked a mode there.
    case permission(id: String, threadID: UUID, change: RemotePermissionChange?)
    /// The same for a thread it is about to start on `choice`.
    case draftPermission(id: String, projectID: UUID?, choice: RemoteModelChoice?, change: RemotePermissionChange?)
    /// A paired device opened the limits: read them again, as opening them on the Mac does.
    case refreshLimits(id: String)
    /// A paired device settles, pins, wakes a thread from its row, or undoes one of those.
    case row(id: String, threadID: UUID, action: RemoteRowAction)
    /// A paired device opened a thread's Snooze menu, or picked a preset in it.
    case snoozeOptions(id: String, threadID: UUID)
    case snooze(id: String, threadID: UUID, preset: String)

    private enum Field: String, CodingKey {
        case type, port, code, message, device, reason, id, count, threadID, text, approvalID, approve, attachments, projectID
        case model, choice, change, workspace, action, preset
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        switch try fields.decode(String.self, forKey: .type) {
        case "listening": self = .listening(port: try fields.decode(Int.self, forKey: .port))
        case "failed":
            self = .failed(code: try fields.decode(String.self, forKey: .code),
                           message: try fields.decodeIfPresent(String.self, forKey: .message) ?? "")
        case "paired": self = .paired(try fields.decode(Paired.self, forKey: .device))
        case "pairingEnded": self = .pairingEnded(reason: try fields.decode(String.self, forKey: .reason))
        case "unpaired": self = .unpaired(id: try fields.decode(String.self, forKey: .id))
        case "seen": self = .seen(id: try fields.decode(String.self, forKey: .id))
        case "clients": self = .clients(try fields.decode(Int.self, forKey: .count))
        case "watch": self = .watch(try fields.decode(UUID.self, forKey: .threadID))
        case "unwatch": self = .unwatch(try fields.decode(UUID.self, forKey: .threadID))
        case "image": self = .image(try RemoteImageRequest(from: decoder))
        case "preview": self = .preview(try RemotePreviewRequest(from: decoder))
        case "send":
            self = .send(id: try fields.decode(String.self, forKey: .id), threadID: try fields.decode(UUID.self, forKey: .threadID),
                         text: try fields.decode(String.self, forKey: .text),
                         attachments: try fields.decodeIfPresent([RemoteUpload].self, forKey: .attachments) ?? [])
        case "create":
            self = .create(id: try fields.decode(String.self, forKey: .id),
                           projectID: try fields.decodeIfPresent(UUID.self, forKey: .projectID),
                           text: try fields.decode(String.self, forKey: .text),
                           attachments: try fields.decodeIfPresent([RemoteUpload].self, forKey: .attachments) ?? [],
                           model: try fields.decodeIfPresent(RemoteModelChoice.self, forKey: .model),
                           workspace: try fields.decodeIfPresent(RemoteWorkspaceChoice.self, forKey: .workspace))
        case "model":
            self = .model(id: try fields.decode(String.self, forKey: .id), threadID: try fields.decode(UUID.self, forKey: .threadID),
                          change: try fields.decodeIfPresent(RemoteModelChange.self, forKey: .change))
        case "draftModel":
            self = .draftModel(id: try fields.decode(String.self, forKey: .id),
                               projectID: try fields.decodeIfPresent(UUID.self, forKey: .projectID),
                               choice: try fields.decodeIfPresent(RemoteModelChoice.self, forKey: .choice),
                               change: try fields.decodeIfPresent(RemoteModelChange.self, forKey: .change))
        case "draftWorkspace":
            self = .draftWorkspace(id: try fields.decode(String.self, forKey: .id),
                                   projectID: try fields.decode(UUID.self, forKey: .projectID))
        case "permission":
            self = .permission(id: try fields.decode(String.self, forKey: .id),
                               threadID: try fields.decode(UUID.self, forKey: .threadID),
                               change: try fields.decodeIfPresent(RemotePermissionChange.self, forKey: .change))
        case "draftPermission":
            self = .draftPermission(id: try fields.decode(String.self, forKey: .id),
                                    projectID: try fields.decodeIfPresent(UUID.self, forKey: .projectID),
                                    choice: try fields.decodeIfPresent(RemoteModelChoice.self, forKey: .choice),
                                    change: try fields.decodeIfPresent(RemotePermissionChange.self, forKey: .change))
        case "refreshLimits":
            self = .refreshLimits(id: try fields.decode(String.self, forKey: .id))
        case "row":
            self = .row(id: try fields.decode(String.self, forKey: .id), threadID: try fields.decode(UUID.self, forKey: .threadID),
                        action: try fields.decode(RemoteRowAction.self, forKey: .action))
        case "snoozeOptions":
            self = .snoozeOptions(id: try fields.decode(String.self, forKey: .id),
                                  threadID: try fields.decode(UUID.self, forKey: .threadID))
        case "snooze":
            self = .snooze(id: try fields.decode(String.self, forKey: .id), threadID: try fields.decode(UUID.self, forKey: .threadID),
                           preset: try fields.decode(String.self, forKey: .preset))
        case "stop":
            self = .stop(id: try fields.decode(String.self, forKey: .id), threadID: try fields.decode(UUID.self, forKey: .threadID))
        case "approval":
            self = .approval(id: try fields.decode(String.self, forKey: .id),
                             threadID: try fields.decode(UUID.self, forKey: .threadID),
                             approvalID: try fields.decode(String.self, forKey: .approvalID),
                             approve: try fields.decode(Bool.self, forKey: .approve))
        case let type:
            throw DecodingError.dataCorruptedError(forKey: .type, in: fields, debugDescription: "Unknown event \(type).")
        }
    }
}

struct RemoteConfigure: Encodable {
    struct Device: Encodable {
        let id: String
        let tokenHash: String
        let login: String
        let name: String
    }

    let type = "configure"
    let port: Int
    /// The address devices open, as their browser names it, and the host names their requests carry.
    let origins: [String]
    let hosts: [String]
    /// Nil leaves the server's devices as they are.
    let devices: [Device]?
    let appName: String
    let dev: Bool
    var uploads: String? = nil
}

struct RemotePairingCommand: Encodable {
    let type = "pairing"
    let code: String?
    /// Milliseconds since 1970, as the server's clock counts.
    let expiresAt: Double?
}

struct RemoteRevoke: Encodable {
    let type = "revoke"
    let id: String
}

/// How a device's request went: nil when it was done, else why it was not.
struct RemoteResult: Encodable {
    let type = "result"
    let id: String
    let error: String?
    /// The thread a `create` started.
    var threadID: UUID?
    /// The model picker a `model` or a `draftModel` asked for.
    var picker: RemoteModelPicker?
    /// Where a thread can start, which a `draftWorkspace` asked for.
    var workspace: RemoteWorkspacePicker?
    /// The permissions a `permission` or a `draftPermission` asked for.
    var permission: RemotePermissionPicker?
    /// The Snooze menu a `snoozeOptions` asked for.
    var snoozes: [RemoteSnoozeOption]?
}

/// A file a paired device sent ahead of its message. The server keeps it in the uploads folder under `id`, a name
/// the server made up; `name` is the file's own, as the device gave it.
struct RemoteUpload: Decodable, Equatable {
    let id: String
    let name: String

    /// The files as the composer would attach them, as dropping them on it does: an image is shrunk to fit, text
    /// must be UTF-8. Read off the main thread, where a photo takes a moment to shrink.
    static func attachments(_ uploads: [RemoteUpload], in directory: URL?) async -> Result<[ComposerAttachment], WorkspaceError> {
        guard !uploads.isEmpty else { return .success([]) }
        guard let directory else { return .failure(WorkspaceError("Attachment unavailable.")) }
        return await Task.detached(priority: .userInitiated) {
            var attachments: [ComposerAttachment] = []
            for upload in uploads {
                // The server names a file with a UUID: nothing else is looked for in the folder.
                guard let file = UUID(uuidString: upload.id) else { return .failure(WorkspaceError("Attachment unavailable.")) }
                let name = displayName(upload.name)
                do {
                    let input = ComposerAttachmentInput.file(directory.appendingPathComponent(file.uuidString.lowercased()))
                    let payload = try input.load()
                    // A TIFF becomes a PNG, and its name follows.
                    let stored = payload.mimeType == "image/png" && ["tif", "tiff"].contains((name as NSString).pathExtension.lowercased())
                        ? (name as NSString).deletingPathExtension + ".png" : name
                    attachments.append(ComposerAttachment(name: stored, payload: payload))
                } catch {
                    return .failure(WorkspaceError("\(name): \(error.localizedDescription)"))
                }
            }
            return .success(attachments)
        }.value
    }

    /// The file's name without any folder, at a length a chip can show.
    static func displayName(_ name: String) -> String {
        let last = (name.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
            .components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return last.isEmpty || last == "/" ? "Attachment" : String(last.prefix(120))
    }
}

@MainActor
protocol RemoteServerConnection: AnyObject {
    var onEvent: ((RemoteServerEvent) -> Void)? { get set }
    var onClose: (() -> Void)? { get set }
    func send(_ command: any Encodable) throws
    func close()
}

extension PiJSONProcess: RemoteServerConnection where Event == RemoteServerEvent {}

// MARK: - Remote access

/// Settings → Remote access: a web app for a phone or another computer on the user's tailnet. While it is on, the app
/// runs its server (Remote, built into the app) on loopback and has `tailscale serve` pass HTTPS requests from the
/// tailnet on to it. Both
/// go away when it is turned off or the app quits.
@MainActor
final class RemoteAccess: ObservableObject {
    @Published private(set) var settings: RemoteAccessSettings
    @Published private(set) var state: RemoteAccessState = .off
    @Published private(set) var pairing: RemotePairing?
    /// Why the last pairing code stopped working before it was used.
    @Published private(set) var pairingNotice: String?
    /// Event streams open now: pages showing the thread list or a thread.
    @Published private(set) var openPages = 0
    @Published private(set) var saveError: String?

    private let store: RemoteAccessStore
    private let appName: String
    private let isDev: Bool
    private let now: () -> Date
    private let makeServer: @MainActor () throws -> any RemoteServerConnection
    private let findTailscale: @MainActor () -> TailscaleCLI?
    private weak var model: WorkspaceModel?
    private var server: (any RemoteServerConnection)?
    private var feed: RemoteThreadFeed?
    private var tailscale: TailscaleCLI?
    /// Counts launches, so what an earlier one was still waiting for is dropped.
    private var launch = 0
    private var portRetries = 0
    private var pairingExpiry: Task<Void, Never>?
    /// The `tailscale serve` setup running now, and the local port it leads to.
    private var serving: (work: Task<Result<ServedAddress, ProblemError>, Never>, port: Int)?
    /// A server that ran this long and then ended is started again by itself, this many times at most.
    static let steadyRun: TimeInterval = 10
    static let maxRestarts = 5
    private var listeningSince: Date?
    private var restarts = 0
    private let imageLoader = RemoteImageLoader()
    private let previewLoader = RemotePreviewLoader()
    private var uploads: URL?

    init(root: URL, model: WorkspaceModel?, appName: String = AboutInfo().name,
         isDev: Bool = AppEdition.current.stage == .dev, now: @escaping () -> Date = Date.init,
         makeServer: (@MainActor () throws -> any RemoteServerConnection)? = nil,
         findTailscale: @escaping @MainActor () -> TailscaleCLI? = {
             TailscaleCLI(searchPath: LoginShellEnvironment.available["PATH"])
         }) {
        store = RemoteAccessStore(root: root)
        settings = store.load()
        self.model = model
        self.appName = appName
        self.isDev = isDev
        self.now = now
        self.makeServer = makeServer ?? { try Self.serverProcess() }
        self.findTailscale = findTailscale
    }

    private static func serverProcess() throws -> any RemoteServerConnection {
        guard let resources = Bundle.main.resourceURL else { throw WorkspaceError("App resources are missing.") }
        let script = resources.appendingPathComponent("Remote/server/server.js").path
        // The server needs nothing from the user's shell.
        return try PiJSONProcess<RemoteServerEvent>(
            config: nil, cwd: NSTemporaryDirectory(),
            executable: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/node"),
            arguments: [script], environment: ["PATH": "/usr/bin:/bin", "NODE_ENV": "production"])
    }

    var isEnabled: Bool { settings.enabled }

    /// Starts the server when the setting was left on. The app calls this once its environment is loaded.
    func start() {
        if settings.enabled, server == nil { startServer() }
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != settings.enabled else { return }
        update { $0.enabled = enabled }
        if enabled {
            portRetries = 0
            restarts = 0
            startServer()
        } else {
            stop(removingServe: true)
        }
    }

    /// Checks Tailscale again, after the user fixed what `state` reported.
    func retry() {
        guard settings.enabled else { return }
        portRetries = 0
        restarts = 0
        if server == nil { startServer() } else { connectTailscale() }
    }

    // MARK: Devices

    func startPairing() {
        guard case .ready = state, let server else { return }
        let pairing = RemotePairing(code: RemotePairing.newCode(), expiresAt: now().addingTimeInterval(RemotePairing.lifetime))
        self.pairing = pairing
        pairingNotice = nil
        try? server.send(RemotePairingCommand(code: pairing.code, expiresAt: pairing.expiresAt.timeIntervalSince1970 * 1000))
        pairingExpiry?.cancel()
        pairingExpiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(RemotePairing.lifetime))
            guard !Task.isCancelled, let self, self.pairing == pairing else { return }
            self.endPairing()
        }
    }

    func cancelPairing() {
        guard pairing != nil else { return }
        endPairing()
        try? server?.send(RemotePairingCommand(code: nil, expiresAt: nil))
    }

    private func endPairing() {
        pairingExpiry?.cancel()
        pairingExpiry = nil
        pairing = nil
    }

    func remove(_ device: RemoteDevice) {
        update { $0.devices.removeAll { $0.id == device.id } }
        try? server?.send(RemoteRevoke(id: device.id))
    }

    // MARK: Server

    private func startServer() {
        launch += 1
        state = .starting
        if settings.port == nil { update { $0.port = Int.random(in: 20_000..<45_000) } }
        guard let port = settings.port else { return }
        do {
            let server = try makeServer()
            self.server = server
            uploads = Self.makeUploadsDirectory()
            server.onEvent = { [weak self, weak server] event in
                guard let self, let server, self.server === server else { return }
                self.handle(event)
            }
            server.onClose = { [weak self, weak server] in
                guard let self, let server, self.server === server else { return }
                self.serverEnded()
            }
            try server.send(configure(port: port, address: nil, withDevices: true))
        } catch {
            server?.close()
            server = nil
            discardUploads()
            state = .problem(.serverFailed(error.localizedDescription))
        }
    }

    /// The server process ended on its own. One that had been running is started again on the same port, where the
    /// devices and the `tailscale serve` entry expect it. One that keeps ending is reported.
    private func serverEnded() {
        let ran = listeningSince.map { now().timeIntervalSince($0) >= Self.steadyRun } ?? false
        if ran, restarts < Self.maxRestarts {
            restarts += 1
            stop(removingServe: false)
            startServer()
        } else {
            stop(removingServe: true)
            state = .problem(.serverFailed(String(localized: "It stopped unexpectedly.")))
        }
    }

    private func configure(port: Int, address: (origin: String, hosts: [String])?, withDevices: Bool) -> RemoteConfigure {
        RemoteConfigure(port: port, origins: address.map { [$0.origin] } ?? [], hosts: address?.hosts ?? [],
                        devices: withDevices ? settings.devices.map {
                            .init(id: $0.id, tokenHash: $0.tokenHash, login: $0.login, name: $0.name)
                        } : nil,
                        appName: appName, dev: isDev, uploads: uploads?.path)
    }

    private func discardUploads() {
        if let uploads { try? FileManager.default.removeItem(at: uploads) }
        uploads = nil
    }

    /// A folder only this user reads, in the user's own temporary folder.
    private static func makeUploadsDirectory() -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("tncode-remote-uploads-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            return directory.resolvingSymlinksInPath()
        } catch {
            return nil
        }
    }

    private func handle(_ event: RemoteServerEvent) {
        switch event {
        case .listening(let port):
            listeningSince = now()
            if settings.port != port { update { $0.port = port } }
            if let model, let server {
                feed = RemoteThreadFeed(model: model) { [weak server] command in try? server?.send(command) }
            }
            connectTailscale()
        case .failed(let code, let message):
            server?.close()
            server = nil
            discardUploads()
            // Something else took the port since it was chosen: move, a few times at most.
            if code == "portInUse", portRetries < 3 {
                portRetries += 1
                update { $0.port = Int.random(in: 20_000..<45_000) }
                startServer()
            } else {
                state = .problem(.serverFailed(message))
            }
        case .paired(let device):
            update {
                $0.devices.removeAll { $0.id == device.id }
                $0.devices.append(RemoteDevice(id: device.id, name: device.name, tokenHash: device.tokenHash,
                                               login: device.login, pairedAt: now(), lastSeenAt: now()))
            }
        case .pairingEnded(let reason):
            if reason == "attempts", pairing != nil {
                pairingNotice = String(localized: "That code was entered wrong too many times. Create a new one.")
            }
            endPairing()
        case .unpaired(let id):
            update { $0.devices.removeAll { $0.id == id } }
        case .seen(let id):
            update { settings in
                if let index = settings.devices.firstIndex(where: { $0.id == id }) { settings.devices[index].lastSeenAt = now() }
            }
        case .clients(let count):
            openPages = count
            feed?.setListening(count > 0)
        case .watch(let threadID):
            feed?.watch(threadID)
        case .unwatch(let threadID):
            feed?.unwatch(threadID)
        case .image(let request):
            sendFile(request.id, device: request.device, error: "image", source: { $0.imageSource(for: request) }) {
                [imageLoader] source, folder in
                await imageLoader.writeReservedFile(source, for: request, in: folder)
            }
        case .preview(let request):
            sendFile(request.id, device: request.device, error: "preview", source: { $0.previewSource(for: request) }) {
                [previewLoader] source, folder in
                await previewLoader.writeReservedFile(source, for: request, in: folder)
            }
        case .send(let id, let threadID, let text, let files):
            guard !files.isEmpty else {
                answer(id) { $0.sendRemoteMessage(text, to: threadID) }
                return
            }
            withAttachments(files, for: id) { model, attachments in
                RemoteResult(id: id, error: model.sendRemoteMessage(text, attachments: attachments, to: threadID))
            }
        case .create(let id, let projectID, let text, let files, let choice, let place):
            withAttachments(files, for: id) { model, attachments in
                switch await model.startRemoteThread(text, attachments: attachments, in: projectID, model: choice,
                                                     workspace: place) {
                case .success(let threadID): RemoteResult(id: id, error: nil, threadID: threadID)
                case .failure(let failure): RemoteResult(id: id, error: failure.message)
                }
            }
        case .model(let id, let threadID, let change):
            answer(id, \.picker) { $0.remoteModelPicker(for: threadID, applying: change) }
        case .draftModel(let id, let projectID, let choice, let change):
            answer(id, \.picker) { $0.remoteDraftModelPicker(in: projectID, choice: choice, applying: change) }
        case .draftWorkspace(let id, let projectID):
            // Git says whether the project has worktrees, which takes a moment.
            guard let server else { return }
            Task { [weak self, weak server] in
                var result = RemoteResult(id: id, error: String(localized: "This project is no longer available."))
                switch await self?.model?.remoteWorkspacePicker(in: projectID) {
                case .success(let picker)?: result = RemoteResult(id: id, error: nil, workspace: picker)
                case .failure(let failure)?: result = RemoteResult(id: id, error: failure.message)
                case nil: break
                }
                guard let self, let server, self.server === server else { return }
                try? server.send(result)
            }
        case .permission(let id, let threadID, let change):
            answer(id, \.permission) { $0.remotePermissionPicker(for: threadID, applying: change) }
        case .draftPermission(let id, let projectID, let choice, let change):
            answer(id, \.permission) { $0.remoteDraftPermissionPicker(in: projectID, choice: choice, applying: change) }
        case .refreshLimits(let id):
            answer(id) { model in
                model.refreshProviderLimits(automatic: true)
                return nil
            }
        case .row(let id, let threadID, let action):
            answer(id) { $0.performRemoteRowAction(action, on: threadID) }
        case .snoozeOptions(let id, let threadID):
            answer(id, \.snoozes) { $0.remoteSnoozeOptions(for: threadID) }
        case .snooze(let id, let threadID, let preset):
            answer(id) { $0.snoozeRemoteThread(threadID, preset: preset) }
        case .stop(let id, let threadID):
            answer(id) { $0.stopRemoteThread(threadID) }
        case .approval(let id, let threadID, let approvalID, let approve):
            answer(id) { $0.answerRemoteApproval(approvalID, in: threadID, decision: approve ? .approve : .decline) }
        }
    }

    private func sendFile<Source: Equatable & Sendable>(
        _ requestID: UUID, device: String, error: String,
        source: @escaping (RemoteThreadFeed) -> Source?,
        write: @escaping (Source, URL) async -> Bool
    ) {
        guard let server else { return }
        let id = requestID.uuidString.lowercased()
        let unavailable = RemoteResult(id: id, error: error)
        guard let uploads, settings.devices.contains(where: { $0.id == device }),
              let file = feed.flatMap(source) else {
            try? server.send(unavailable)
            return
        }

        Task { [weak self, weak server] in
            let saved = await write(file, uploads)
            guard let self, let server, self.server === server else { return }
            let allowed = saved && self.settings.devices.contains(where: { $0.id == device })
                && self.feed.flatMap(source) == file
            try? server.send(allowed ? RemoteResult(id: id, error: nil) : unavailable)
        }
    }

    /// Does what a paired device asked in a thread and tells the server how it went.
    private func answer(_ id: String, _ work: (WorkspaceModel) -> String?) {
        let error = model.map(work) ?? String(localized: "This thread is no longer available.")
        try? server?.send(RemoteResult(id: id, error: error))
    }

    /// Sends a paired device the picker it asked for, in the result's `field`, or why there is none.
    private func answer<Picker>(_ id: String, _ field: WritableKeyPath<RemoteResult, Picker?>,
                                _ work: (WorkspaceModel) -> Result<Picker, WorkspaceError>) {
        var result = RemoteResult(id: id, error: nil)
        switch model.map(work) {
        case .success(let picker)?: result[keyPath: field] = picker
        case .failure(let failure)?: result = RemoteResult(id: id, error: failure.message)
        case nil: result = RemoteResult(id: id, error: String(localized: "This thread is no longer available."))
        }
        try? server?.send(result)
    }

    /// Reads the files a device sent with its request, does the request with them, and tells the server how it went:
    /// the server that asked, if it is still the one running.
    private func withAttachments(_ files: [RemoteUpload], for id: String,
                                 _ work: @escaping @MainActor (WorkspaceModel, [ComposerAttachment]) async -> RemoteResult) {
        guard let server else { return }
        let directory = uploads
        Task { [weak self, weak server] in
            let result: RemoteResult
            switch await RemoteUpload.attachments(files, in: directory) {
            case .failure(let failure): result = RemoteResult(id: id, error: failure.message)
            case .success(let attachments):
                if let model = self?.model { result = await work(model, attachments) }
                else { result = RemoteResult(id: id, error: String(localized: "This thread is no longer available.")) }
            }
            guard let self, let server, self.server === server else { return }
            try? server.send(result)
        }
    }

    // MARK: Tailscale

    /// Finds the HTTPS port to serve on, has `tailscale serve` pass it on to the server, and tells the server the
    /// address its pages come from.
    private func connectTailscale() {
        guard let port = settings.port, server != nil else { return }
        let launch = self.launch
        state = .starting
        guard let cli = findTailscale() else {
            state = .problem(.tailscaleMissing)
            return
        }
        tailscale = cli
        let stale = settings.served
        let work = Task.detached { await Self.serve(cli, port: port, stale: stale) }
        serving = (work, port)
        Task { [weak self] in
            let outcome = await work.value
            guard let self else { return }
            if self.serving?.work == work { self.serving = nil }
            guard self.launch == launch, self.server != nil else {
                guard case .success(let served) = outcome else { return }
                let made = RemoteAccessSettings.Served(httpsPort: served.httpsPort, localPort: port)
                if self.server == nil || self.settings.port != port {
                    // Turned off, or moved to another port, while Tailscale was being set up: the entry just made
                    // leads nowhere.
                    Task.detached { await Self.stopServing(cli, served: made) }
                } else {
                    // Started again on the same port: the entry is this app's, whatever the new start finds.
                    self.update { $0.served = made }
                }
                return
            }
            switch outcome {
            case .failure(let failure):
                self.state = .problem(failure.problem)
            case .success(let served):
                self.update { $0.served = .init(httpsPort: served.httpsPort, localPort: port) }
                let host = served.httpsPort == 443 ? served.name : "\(served.name):\(served.httpsPort)"
                let hosts = served.httpsPort == 443 ? [served.name, "\(served.name):443"] : [host]
                try? self.server?.send(self.configure(port: port, address: ("https://\(host)", hosts), withDevices: false))
                self.state = URL(string: "https://\(host)").map(RemoteAccessState.ready)
                    ?? .problem(.tailscaleFailed(host))
            }
        }
    }

    private struct ServedAddress {
        let name: String
        let httpsPort: Int
    }

    private struct ProblemError: Error {
        let problem: RemoteAccessProblem
    }

    private nonisolated static func serve(_ cli: TailscaleCLI, port: Int,
                                          stale: RemoteAccessSettings.Served?) async -> Result<ServedAddress, ProblemError> {
        do {
            let status = try await cli.status()
            guard status.isRunning, let name = status.dnsName else { return .failure(.init(problem: .tailscaleStopped)) }
            guard status.hasCertificate else { return .failure(.init(problem: .httpsDisabled)) }
            var config = try await cli.serveConfig()
            // An entry this app made for a port it has since left would now lead to whatever took that port.
            if let stale, stale.localPort != port, config.proxies[stale.httpsPort] == TailscaleCLI.target(port: stale.localPort) {
                try await cli.stopServing(httpsPort: stale.httpsPort)
                config = try await cli.serveConfig()
            }
            let target = TailscaleCLI.target(port: port)
            guard let httpsPort = config.port(for: target) else { return .failure(.init(problem: .portsTaken)) }
            if config.proxies[httpsPort] != target { try await cli.serve(httpsPort: httpsPort, localPort: port) }
            return .success(ServedAddress(name: name, httpsPort: httpsPort))
        } catch {
            return .failure(.init(problem: .tailscaleFailed(error.localizedDescription)))
        }
    }

    /// Removes the `tailscale serve` entry if it is still the one this app made.
    private nonisolated static func stopServing(_ cli: TailscaleCLI, served: RemoteAccessSettings.Served) async {
        guard let config = try? await cli.serveConfig(),
              config.proxies[served.httpsPort] == TailscaleCLI.target(port: served.localPort) else { return }
        try? await cli.stopServing(httpsPort: served.httpsPort)
    }

    // MARK: Stopping

    private func stop(removingServe: Bool) {
        launch += 1
        endPairing()
        pairingNotice = nil
        feed?.stop()
        feed = nil
        server?.onEvent = nil
        server?.onClose = nil
        server?.close()
        server = nil
        discardUploads()
        listeningSince = nil
        openPages = 0
        state = .off
        guard removingServe, let served = settings.served, let cli = tailscale ?? findTailscale() else { return }
        update { $0.served = nil }
        Task.detached { await Self.stopServing(cli, served: served) }
    }

    /// The app is quitting: the server stops, and the tailnet's way in is closed before the process exits, so that the
    /// address does not lead to whatever uses the port next.
    func terminate() {
        let setup = serving
        stop(removingServe: false)
        let served = settings.served
        guard served != nil || setup != nil, let cli = tailscale ?? findTailscale() else { return }
        update { $0.served = nil }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            var entries = [served].compactMap { $0 }
            // A setup still running may add its entry yet: it is waited for, as long as quitting allows.
            if let setup, case .success(let address) = await setup.work.value {
                entries.append(.init(httpsPort: address.httpsPort, localPort: setup.port))
            }
            for entry in entries { await Self.stopServing(cli, served: entry) }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 3)
    }

    private func update(_ change: (inout RemoteAccessSettings) -> Void) {
        var changed = settings
        change(&changed)
        guard changed != settings else { return }
        settings = changed
        do {
            try store.save(changed)
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
    }
}

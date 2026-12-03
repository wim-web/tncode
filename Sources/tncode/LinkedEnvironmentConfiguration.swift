import CryptoKit
import Darwin
import Foundation

struct LinkedEnvironmentConfiguration: Decodable, Equatable {
    struct Project: Codable, Equatable {
        struct Worktree: Codable, Equatable {
            let baseRef: String
            let startFromOrigin: Bool
        }

        let projectId: String
        let workspaceRoot: String
        let repository: String?
        let allowSharedCheckout: Bool
        let worktree: Worktree?
    }

    let environmentId: String
    let label: String
    let origin: URL
    let maximumRuntimeMode: DelegationRuntimeMode
    let projects: [Project]

    static func load(from root: URL) throws -> [Self] {
        let file = root.appendingPathComponent("linked-environments.json")
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
        guard let environments = try? JSONDecoder().decode([Self].self, from: data),
              Set(environments.map(\.environmentId)).count == environments.count,
              environments.allSatisfy(\.isValid) else {
            throw LinkedDelegationError.invalidConfiguration
        }
        return environments
    }

    private var isValid: Bool {
        guard let parts = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              parts.path.isEmpty || parts.path == "/",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !environmentId.isEmpty, !label.isEmpty,
              Set(projects.map(\.projectId)).count == projects.count else { return false }
        return projects.allSatisfy { project in
            !project.projectId.isEmpty && !project.workspaceRoot.isEmpty &&
                (project.allowSharedCheckout || project.worktree != nil) &&
                project.worktree?.baseRef.isEmpty != true
        }
    }

    func project(for request: RemoteDelegationStart) throws -> Project {
        let matches = projects.filter { project in
            if let projectId = request.projectId { return project.projectId == projectId }
            guard let repository = request.repository else { return false }
            return project.repository == repository
        }
        guard matches.count == 1, let project = matches.first else {
            throw LinkedDelegationError.projectNotGranted
        }
        switch request.isolation {
        case .shared:
            guard project.allowSharedCheckout else { throw LinkedDelegationError.checkoutNotGranted }
        case .worktree:
            guard project.worktree != nil else { throw LinkedDelegationError.checkoutNotGranted }
        }
        guard request.inheritsRuntimeMode == true || request.runtimeMode.linkRank <= maximumRuntimeMode.linkRank else {
            throw LinkedDelegationError.modeNotGranted
        }
        return project
    }

    var originURL: URL { origin.absoluteString.hasSuffix("/") ? origin.deletingLastPathComponent() : origin }

    func credentialAccount(root: URL) -> String {
        linkedDelegationDigest(Data("\(root.resolvingSymlinksInPath().path)\n\(environmentId)\n\(originURL.absoluteString)".utf8))
    }
}

extension DelegationRuntimeMode {
    var linkRank: Int {
        switch self {
        case .approvalRequired: 0
        case .autoAcceptEdits: 1
        case .auto: 2
        case .fullAccess: 3
        }
    }
}

func linkedDelegationDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

let linkedEnvironmentVault = KeyVault(service: "dev.tncode.linked-environment")

enum LinkedEnvironmentPairing {
    static func run(root: URL, environmentId: String?) -> Never {
        guard let environmentId, isatty(STDIN_FILENO) == 0,
              let code = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else {
            FileHandle.standardError.write(Data("Pass an environment ID and pipe the pairing code on standard input.\n".utf8))
            exit(2)
        }
        Task.detached {
            do {
                guard let environment = try LinkedEnvironmentConfiguration.load(from: root)
                    .first(where: { $0.environmentId == environmentId }) else {
                    throw LinkedDelegationError.environmentNotConfigured
                }
                let credential = try await LinkedEnvironmentHTTP().pair(environment: environment, code: code)
                try linkedEnvironmentVault.save(credential.token, account: environment.credentialAccount(root: root))
                print("Linked environment paired.")
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("Pairing failed. \(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        dispatchMain()
    }
}

enum LinkedDelegationError: LocalizedError, Equatable {
    case invalidConfiguration
    case environmentNotConfigured
    case pairingRequired
    case pairingRejected
    case hostIdentityMismatch
    case incompatibleHost
    case projectNotGranted
    case checkoutNotGranted
    case modeNotGranted
    case missingLaunchReceipt
    case changedTask
    case changedGrant
    case invalidTask
    case unavailable
    case unexpectedResponse
    case http(Int)
    case refused(String)
    case threadNotFound, runNotFound

    var isLaunchRejection: Bool {
        switch self {
        case .invalidConfiguration, .environmentNotConfigured, .projectNotGranted, .checkoutNotGranted,
             .modeNotGranted, .changedTask, .changedGrant, .invalidTask, .hostIdentityMismatch, .incompatibleHost:
            true
        case .refused(let code):
            ["capability_denied", "invalid_request", "model_unavailable", "provider_unavailable"].contains(code)
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: "Check the format of linked-environments.json in the tncode data folder."
        case .environmentNotConfigured: "This linked environment is missing from linked-environments.json."
        case .pairingRequired: "The linked environment needs an active pairing grant."
        case .pairingRejected: "The linked environment refused the pairing request."
        case .hostIdentityMismatch: "The address answered as a different T3 environment."
        case .incompatibleHost: "Update the linked environment to a T3 version that enforces peer link permissions."
        case .projectNotGranted: "Choose one project granted in linked-environments.json."
        case .checkoutNotGranted: "This checkout is outside the grant for the linked project."
        case .modeNotGranted: "The requested runtime mode exceeds the linked environment grant."
        case .missingLaunchReceipt: "This remote task has no local launch record."
        case .changedTask: "This remote task ID already belongs to a different launch request."
        case .changedGrant: "The original environment or pairing grant for this remote task has changed."
        case .invalidTask: "Provide a nonempty task, title, provider instance, and model."
        case .unavailable: "The linked environment did not answer."
        case .unexpectedResponse: "The linked environment returned an unexpected response."
        case .http(let status): "The linked environment returned HTTP \(status)."
        case .refused(let code): "The linked environment refused the request (\(code))."
        case .threadNotFound: "The linked environment could not find the task thread."
        case .runNotFound: "The linked environment could not find the task run."
        }
    }
}

import Foundation
import Security

struct KeyVault {
    let service: String

    static func validatedKey(_ key: String) throws -> String {
        guard key.count >= 8, key.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }) else {
            throw WorkspaceError("Enter the API key as a single line of at least eight characters.")
        }
        return key
    }

    private func perform(_ operation: KeychainOperation, account: String, value: Data? = nil) throws -> KeychainItem.Reply {
        let item = KeychainItem(service: service, account: account)
        if KeychainIPC.vaultServices.contains(service),
           let marker = Bundle.main.object(forInfoDictionaryKey: KeychainIPC.infoKey) {
            guard marker as? String == KeychainIPC.serviceName else { throw CocoaError(.xpcConnectionInvalid) }
            return try KeychainClient(item: item, operation: operation, value: value).perform()
        }
        return item.perform(operation, value: value)
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else { throw WorkspaceError(String(localized: "Keychain access failed (\(status)).")) }
    }

    func read(_ account: String) throws -> String? {
        let result = try perform(.read, account: account)
        if result.status == errSecItemNotFound { return nil }
        try check(result.status)
        guard let data = result.data, let key = String(data: data, encoding: .utf8) else {
            throw WorkspaceError("The saved API key is invalid.")
        }
        return key
    }

    func exists(_ account: String) throws -> Bool {
        let status = KeychainItem(service: service, account: account).existenceStatus()
        if status == errSecItemNotFound { return false }
        try check(status)
        return true
    }

    func save(_ key: String, account: String) throws {
        try check(perform(.save, account: account, value: Data(key.utf8)).status)
    }

    func remove(_ account: String) throws {
        try check(perform(.remove, account: account).status)
    }
}

/// Pi's API-key credential for a provider whose entry asks more than a key, such as Amazon Bedrock's AWS profile or
/// Cloudflare's account: kept in the Keychain as JSON, which worker.mjs reads back. A plain key stays a plain string.
struct PiAPIKeyCredential: Codable, Equatable {
    var key: String?
    var env: [String: String]?

    init(key: String? = nil, env: [String: String]? = nil) {
        self.key = key
        self.env = env
    }

    /// The credential saved as JSON, or nil for a plain key.
    init?(stored: String) {
        guard stored.hasPrefix("{"), let credential = try? JSONDecoder().decode(Self.self, from: Data(stored.utf8)) else {
            return nil
        }
        self = credential
    }

    var stored: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// The part that must never reach a prompt or a transcript. A credential without a key, such as an AWS profile,
    /// has none: empty, which still counts as saved.
    static func secret(in stored: String) -> String {
        guard let credential = PiAPIKeyCredential(stored: stored) else { return stored }
        return credential.key ?? ""
    }
}

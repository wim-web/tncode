import Foundation
import Security

enum KeychainIPC {
    static let serviceName = "dev.tncode.Keychain"
    static let infoKey = "TNCodeKeychainService"
    static let vaultServices = ["dev.tncode.model-key", "dev.tncode.linked-environment"]
    private static let certificate = #"certificate leaf = H"BD4A065918A7C625960338A55969126B2D57E998""#
    static let serviceRequirement = #"identifier "\#(serviceName)" and \#(certificate)"#
    static let clientRequirement = #"identifier "dev.tncode.app" and \#(certificate) and info[\#(infoKey)] = "\#(serviceName)""#
}

@objc(TNCodeKeychainServiceProtocol) protocol KeychainServiceProtocol {
    func perform(withReply reply: @escaping (Data?, Int32) -> Void)
}

@objc(TNCodeKeychainRequestProtocol) protocol KeychainRequestProtocol {
    func getRequest(withReply reply: @escaping (String, String, Int, Data?) -> Void)
}

enum KeychainOperation: Int {
    case read, save, remove
}

struct KeychainItem {
    typealias Reply = (data: Data?, status: OSStatus)

    let service: String
    let account: String

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    func existenceStatus() -> OSStatus {
        SecItemCopyMatching(query as CFDictionary, nil)
    }

    func perform(_ operation: KeychainOperation, value: Data?) -> Reply {
        var request = query
        switch operation {
        case .read:
            request[kSecReturnData as String] = true
            var result: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &result)
            return (result as? Data, status)
        case .save:
            guard let value else { return (nil, errSecParam) }
            let changes = [kSecValueData as String: value]
            let status = SecItemUpdate(request as CFDictionary, changes as CFDictionary)
            if status == errSecItemNotFound {
                request[kSecValueData as String] = value
                return (nil, SecItemAdd(request as CFDictionary, nil))
            }
            return (nil, status)
        case .remove:
            let status = SecItemDelete(request as CFDictionary)
            return (nil, status == errSecItemNotFound ? errSecSuccess : status)
        }
    }
}

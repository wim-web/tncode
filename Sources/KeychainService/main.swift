import Foundation
import Security

final class KeychainService: NSObject, NSXPCListenerDelegate, KeychainServiceProtocol {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(KeychainIPC.clientRequirement)
        connection.exportedInterface = NSXPCInterface(with: KeychainServiceProtocol.self)
        connection.exportedObject = self
        connection.remoteObjectInterface = NSXPCInterface(with: KeychainRequestProtocol.self)
        connection.activate()
        return true
    }

    func perform(withReply reply: @escaping (Data?, Int32) -> Void) {
        guard let connection = NSXPCConnection.current() else {
            reply(nil, errSecNotAvailable)
            return
        }
        let client = connection.remoteObjectProxyWithErrorHandler { _ in reply(nil, errSecNotAvailable) }
        guard let request = client as? KeychainRequestProtocol else {
            reply(nil, errSecParam)
            return
        }
        request.getRequest { service, account, rawOperation, value in
            guard KeychainIPC.vaultServices.contains(service), let operation = KeychainOperation(rawValue: rawOperation) else {
                reply(nil, errSecParam)
                return
            }
            let result = KeychainItem(service: service, account: account).perform(operation, value: value)
            reply(result.data, result.status)
        }
    }
}

let service = KeychainService()
let listener = NSXPCListener.service()
listener.delegate = service
listener.resume()

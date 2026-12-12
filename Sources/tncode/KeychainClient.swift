import Foundation

final class KeychainClient: NSObject, KeychainRequestProtocol {
    let item: KeychainItem
    let operation: KeychainOperation
    let value: Data?

    init(item: KeychainItem, operation: KeychainOperation, value: Data?) {
        self.item = item
        self.operation = operation
        self.value = value
    }

    func perform() throws -> KeychainItem.Reply {
        let connection = NSXPCConnection(serviceName: KeychainIPC.serviceName)
        connection.setCodeSigningRequirement(KeychainIPC.serviceRequirement)
        connection.remoteObjectInterface = NSXPCInterface(with: KeychainServiceProtocol.self)
        connection.exportedInterface = NSXPCInterface(with: KeychainRequestProtocol.self)
        connection.exportedObject = self
        connection.interruptionHandler = { connection.invalidate() }
        connection.activate()
        defer { connection.invalidate() }

        var result: Result<KeychainItem.Reply, Error> = .failure(CocoaError(.xpcConnectionReplyInvalid))
        let service = connection.synchronousRemoteObjectProxyWithErrorHandler { result = .failure($0) }
        (service as? KeychainServiceProtocol)?.perform { data, status in
            result = .success((data, status))
        }
        return try result.get()
    }

    // XPC checks the helper's signature before dispatching this call. The reply belongs to
    // that invocation, so a new helper after an interruption cannot receive the value.
    func getRequest(withReply reply: @escaping (String, String, Int, Data?) -> Void) {
        reply(item.service, item.account, operation.rawValue, value)
    }
}

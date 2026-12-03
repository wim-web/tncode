import CryptoKit
import Foundation
import Security

final class LinkedEnvironmentHTTP {
    private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    struct Credential {
        let token: String
        let sessionId: String

        init(_ token: String) throws {
            struct Claims: Decodable {
                let sid: String
                let kind: String
                let method: String
                let plk: Int
            }
            let parts = token.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy(Self.isBase64URL) }),
                  let payload = Data(base64URL: parts[0]),
                  let claims = try? JSONDecoder().decode(Claims.self, from: payload),
                  !claims.sid.isEmpty, claims.kind == "session", claims.method == "bearer-access-token",
                  claims.plk == 1 else {
                throw LinkedDelegationError.pairingRequired
            }
            self.token = token
            self.sessionId = claims.sid
        }

        private static func isBase64URL(_ byte: UInt8) -> Bool {
            switch byte {
            case 45, 48...57, 65...90, 95, 97...122: true
            default: false
            }
        }
    }

    struct MCP {
        let origin: URL
        let credential: Credential
        let limit: String
        let sessionId: String
    }

    private let session: URLSession
    private static let callback = "http://127.0.0.1/t3code-peer-link"
    private static let protocolVersion = "2025-06-18"

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 40
        configuration.timeoutIntervalForResource = 60
        session = URLSession(configuration: configuration, delegate: RefuseRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func verify(_ environment: LinkedEnvironmentConfiguration) async throws {
        struct Identity: Decodable {
            struct Capabilities: Decodable {
                let mcpModeLimitHeader: Bool?
                let linkFence: Bool?
            }
            let environmentId: String
            let capabilities: Capabilities
        }
        let (data, _) = try await send(URLRequest(url: endpoint(environment.originURL, "/.well-known/t3/environment")))
        let identity: Identity = try decode(data)
        guard identity.environmentId == environment.environmentId else { throw LinkedDelegationError.hostIdentityMismatch }
        guard identity.capabilities.mcpModeLimitHeader == true, identity.capabilities.linkFence == true else {
            throw LinkedDelegationError.incompatibleHost
        }
    }

    func pair(environment: LinkedEnvironmentConfiguration, code: String) async throws -> Credential {
        struct Registration: Decodable { let client_id: String }
        struct Decision: Decodable { let redirectTo: String }
        struct Token: Decodable { let access_token: String }

        try await verify(environment)
        let origin = environment.originURL
        let verifier = try Self.randomValue(bytes: 32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = try Self.randomValue(bytes: 16)
        let resource = endpoint(origin, "/mcp").absoluteString
        let registration: Registration = try await oauth(origin, "/oauth/mcp/register", json: [
            "client_name": "T3 Code · tncode",
            "software_id": "t3code-peer-link",
            "redirect_uris": [Self.callback]
        ])
        let authorization = [
            "response_type": "code", "client_id": registration.client_id, "redirect_uri": Self.callback,
            "code_challenge": challenge, "code_challenge_method": "S256", "state": state, "resource": resource
        ]
        let decision: Decision = try await oauth(origin, "/oauth/mcp/decision", json: [
            "authorization": authorization,
            "decision": ["_tag": "pairing-code", "access": environment.maximumRuntimeMode.rawValue, "code": code]
        ])
        guard var redirect = URLComponents(string: decision.redirectTo),
              let query = redirect.queryItems, query.filter({ $0.name == "state" }).map(\.value) == [state],
              query.filter({ $0.name == "code" }).count == 1,
              let exchangeCode = query.first(where: { $0.name == "code" })?.value, !exchangeCode.isEmpty else {
            throw LinkedDelegationError.pairingRejected
        }
        redirect.query = nil
        guard redirect.string == Self.callback else { throw LinkedDelegationError.pairingRejected }
        let token: Token = try await oauth(origin, "/oauth/mcp/token", form: [
            "grant_type": "authorization_code", "code": exchangeCode, "redirect_uri": Self.callback,
            "client_id": registration.client_id, "code_verifier": verifier, "resource": resource
        ])
        return try Credential(token.access_token)
    }

    func connect(environment: LinkedEnvironmentConfiguration, credential: Credential,
                 mode: DelegationRuntimeMode, interaction: DelegationInteractionMode) async throws -> MCP {
        try await verify(environment)
        let origin = environment.originURL
        let limit = "\(mode.rawValue)/\(interaction.rawValue)"
        let (data, response) = try await mcp(origin: origin, credential: credential, limit: limit, sessionId: nil, body: [
            "jsonrpc": "2.0", "id": 0, "method": "initialize",
            "params": ["protocolVersion": Self.protocolVersion, "capabilities": [:],
                       "clientInfo": ["name": "tncode", "version": "1"]]
        ])
        struct Initialized: Decodable { let protocolVersion: String }
        let initialized: RPC<Initialized> = try rpc(data, response: response)
        guard initialized.id == 0, initialized.result?.protocolVersion == Self.protocolVersion,
              let sessionId = response.value(forHTTPHeaderField: "MCP-Session-Id"), !sessionId.isEmpty else {
            throw LinkedDelegationError.unexpectedResponse
        }
        _ = try await mcp(origin: origin, credential: credential, limit: limit, sessionId: sessionId, body: [
            "jsonrpc": "2.0", "method": "notifications/initialized"
        ])
        return MCP(origin: origin, credential: credential, limit: limit, sessionId: sessionId)
    }

    func close(_ connection: MCP) async {
        var request = URLRequest(url: endpoint(connection.origin, "/mcp"), timeoutInterval: 2)
        request.httpMethod = "DELETE"
        setMCPHeaders(&request, credential: connection.credential, limit: connection.limit, sessionId: connection.sessionId)
        _ = try? await send(request)
    }

    func call<Result: Decodable>(_ name: String, _ params: some Encodable, on connection: MCP) async throws -> Result {
        let args = try JSONSerialization.jsonObject(with: JSONEncoder().encode(params))
        let (data, response) = try await mcp(origin: connection.origin, credential: connection.credential,
                                            limit: connection.limit, sessionId: connection.sessionId, body: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": args]
        ])
        let result: RPC<ToolReply<Result>> = try rpc(data, response: response)
        guard result.id == 1, let reply = result.result else { throw LinkedDelegationError.unexpectedResponse }
        if reply.isError == true {
            switch reply.failure?.code {
            case "run_not_found": throw LinkedDelegationError.runNotFound
            case "thread_not_found": throw LinkedDelegationError.threadNotFound
            case "capability_denied": throw LinkedDelegationError.refused("capability_denied")
            case "runtime_mode_escalation_denied": throw LinkedDelegationError.modeNotGranted
            case "provider_unavailable": throw LinkedDelegationError.refused("provider_unavailable")
            case "model_unavailable": throw LinkedDelegationError.refused("model_unavailable")
            case "invalid_request": throw LinkedDelegationError.refused("invalid_request")
            default: throw LinkedDelegationError.refused("tool_error")
            }
        }
        if let structured = reply.structuredContent { return structured }
        guard let text = reply.text else { throw LinkedDelegationError.unexpectedResponse }
        return try decode(Data(text.utf8))
    }

    private struct RPC<Result: Decodable>: Decodable {
        let id: Int?
        let result: Result?
    }

    private struct Failure: Decodable { let code: String }

    private struct ToolReply<Result: Decodable>: Decodable {
        struct Content: Decodable { let text: String? }
        enum CodingKeys: String, CodingKey { case content, structuredContent, isError }
        let text: String?
        let structuredContent: Result?
        let isError: Bool?
        let failure: Failure?

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            text = try container.decodeIfPresent([Content].self, forKey: .content)?
                .compactMap(\.text).joined()
            isError = try container.decodeIfPresent(Bool.self, forKey: .isError)
            if isError == true {
                structuredContent = nil
                failure = (try? container.decode(Failure.self, forKey: .structuredContent))
                    ?? text.flatMap { try? JSONDecoder().decode(Failure.self, from: Data($0.utf8)) }
            } else {
                structuredContent = try container.decodeIfPresent(Result.self, forKey: .structuredContent)
                failure = nil
            }
        }
    }

    private func mcp(origin: URL, credential: Credential, limit: String, sessionId: String?,
                     body: [String: Any]) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: endpoint(origin, "/mcp"))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        setMCPHeaders(&request, credential: credential, limit: limit, sessionId: sessionId)
        return try await send(request)
    }

    private func setMCPHeaders(_ request: inout URLRequest, credential: Credential, limit: String, sessionId: String?) {
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        request.setValue(limit, forHTTPHeaderField: "T3-Mode-Limit")
        if let sessionId {
            request.setValue(sessionId, forHTTPHeaderField: "MCP-Session-Id")
            request.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        }
    }

    private func rpc<Result: Decodable>(_ data: Data, response: HTTPURLResponse) throws -> RPC<Result> {
        guard response.value(forHTTPHeaderField: "Content-Type")?.contains("text/event-stream") == true else {
            return try decode(data)
        }
        for event in String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n\n") {
            let body = event.split(separator: "\n").filter { $0.hasPrefix("data:") }
                .map { $0.dropFirst(5) }.joined(separator: "\n")
            if let reply = try? JSONDecoder().decode(RPC<Result>.self, from: Data(body.utf8)), reply.id != nil {
                return reply
            }
        }
        throw LinkedDelegationError.unexpectedResponse
    }

    private func oauth<Result: Decodable>(_ origin: URL, _ path: String,
                                          json: [String: Any]? = nil, form: [String: String]? = nil) async throws -> Result {
        var request = URLRequest(url: endpoint(origin, path))
        request.httpMethod = "POST"
        if let form {
            var components = URLComponents()
            components.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
            request.httpBody = components.percentEncodedQuery.map { Data($0.utf8) }
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        } else {
            request.httpBody = try JSONSerialization.data(withJSONObject: json ?? [:])
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, _) = try await send(request)
            return try decode(data)
        } catch LinkedDelegationError.http(400) {
            throw LinkedDelegationError.pairingRejected
        }
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw LinkedDelegationError.unavailable
        }
        guard let response = response as? HTTPURLResponse else { throw LinkedDelegationError.unexpectedResponse }
        if response.statusCode == 401 { throw LinkedDelegationError.pairingRequired }
        guard (200..<300).contains(response.statusCode) else { throw LinkedDelegationError.http(response.statusCode) }
        return (data, response)
    }

    private func decode<Value: Decodable>(_ data: Data) throws -> Value {
        guard let value = try? JSONDecoder().decode(Value.self, from: data) else {
            throw LinkedDelegationError.unexpectedResponse
        }
        return value
    }

    private func endpoint(_ origin: URL, _ path: String) -> URL {
        origin.appendingPathComponent(String(path.dropFirst()))
    }

    private static func randomValue(bytes: Int) throws -> String {
        var data = Data(count: bytes)
        let status = data.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, bytes, buffer.baseAddress!)
        }
        guard status == errSecSuccess else { throw LinkedDelegationError.pairingRejected }
        return data.base64URL
    }
}

private extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL value: Substring) {
        let base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))
    }
}

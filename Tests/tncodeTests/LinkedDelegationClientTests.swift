import CryptoKit
import Foundation
import os
import XCTest
@testable import tncode

final class LinkedDelegationClientTests: XCTestCase {
    @MainActor
    func testRecoversLostLaunchReplyAndReadsTheOriginalResultAfterRestart() async throws {
        let fixture = try Fixture()
        let request = fixture.request(isolation: .worktree)
        fixture.peer.loseNextLaunchReply = true

        do {
            _ = try await fixture.client().start(request)
            XCTFail("The first launch response should be lost")
        } catch {
            XCTAssertEqual(error as? LinkedDelegationError, .unavailable)
        }

        let restarted = fixture.client()
        let launch = try await restarted.start(request)
        XCTAssertEqual(launch.status, .running)
        XCTAssertEqual(launch.runId, "run-1")
        XCTAssertEqual(launch.providerInstanceId, "codex-box")
        XCTAssertEqual(launch.model, "model-box")
        XCTAssertEqual(launch.child?.environmentId, "build-box")
        let link = try XCTUnwrap(launch.child?.link.flatMap(URL.init(string:)))
        XCTAssertEqual(link.host, fixture.host)
        XCTAssertEqual(link.path, "/threads/build-box/\(try XCTUnwrap(launch.child?.threadId))")
        XCTAssertEqual(fixture.peer.numberOfLaunchRequests, 2)
        XCTAssertEqual(fixture.peer.numberOfChildren, 1)

        let sent = try XCTUnwrap(fixture.peer.lastLaunch)
        XCTAssertEqual(sent["projectId"] as? String, "repo-box")
        XCTAssertEqual(sent["message"] as? String, "Read literal $HOME and `git status` in the test fixture.")
        XCTAssertEqual(sent["runtimeMode"] as? String, "approval-required")
        XCTAssertEqual(sent["interactionMode"] as? String, "plan")
        let selection = try XCTUnwrap(sent["modelSelection"] as? [String: Any])
        let option = (selection["options"] as? [[String: Any]])?.first
        XCTAssertEqual(option?["id"] as? String, "effort")
        XCTAssertEqual(option?["value"] as? String, "high")
        let workspace = try XCTUnwrap(sent["workspaceStrategy"] as? [String: Any])
        XCTAssertEqual(workspace["type"] as? String, "worktree")
        XCTAssertEqual(workspace["baseRef"] as? String, "origin/main")
        XCTAssertEqual(workspace["startFromOrigin"] as? Bool, true)

        fixture.peer.runStatus = "completed"
        let completed = try await fixture.client().status(request.address)
        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(completed.summary, "The original run's complete reply.")
        XCTAssertEqual(completed.executedModel, "model-reported")
        XCTAssertEqual(fixture.peer.numberOfLaunchRequests, 2)

        let changed = fixture.request(address: request.address, isolation: .shared)
        do {
            _ = try await restarted.start(changed)
            XCTFail("A task ID must keep the launch it first recorded")
        } catch let error as RemoteDelegationRejected {
            XCTAssertEqual(error.localizedDescription, LinkedDelegationError.changedTask.localizedDescription)
        }
    }

    @MainActor
    func testFollowsTheOriginalRunContinuationInsteadOfAnUnrelatedRun() async throws {
        let fixture = try Fixture()
        let request = fixture.request()
        let started = try await fixture.client().start(request)
        XCTAssertEqual(started.runId, "run-1")

        fixture.peer.runStatus = "interrupted"
        fixture.peer.continuationStatus = "running"
        let continuing = try await fixture.client().status(request.address)
        XCTAssertEqual(continuing.runId, "continuation")
        XCTAssertEqual(continuing.status, .running)

        fixture.peer.continuationStatus = "completed"
        let completed = try await fixture.client().status(request.address)
        XCTAssertEqual(completed.runId, "continuation")
        XCTAssertEqual(completed.status, .completed)
        XCTAssertEqual(completed.summary, "The original run's complete reply.")
        XCTAssertEqual(fixture.peer.numberOfChildren, 1)
    }

    @MainActor
    func testWaitsForNestedWorkAndReturnsItsResultRun() async throws {
        let fixture = try Fixture()
        let request = fixture.request()
        _ = try await fixture.client().start(request)
        fixture.peer.runStatus = "completed"
        fixture.peer.continuationStatus = "running"
        let waiting = try await fixture.client().status(request.address)
        XCTAssertEqual(waiting.status, .waiting)
        XCTAssertNil(waiting.summary)

        fixture.peer.continuationStatus = "completed"
        let finished = try await fixture.client().status(request.address)
        XCTAssertEqual(finished.runId, "continuation")
        XCTAssertEqual(finished.summary, "The original run's complete reply.")
    }

    @MainActor
    func testCancellationFindsTheOriginalRunWithoutResendingThePrompt() async throws {
        let fixture = try Fixture()
        let request = fixture.request(projectId: "repo-box")
        fixture.peer.loseNextLaunchReply = true
        fixture.peer.runStatus = "queued"

        do {
            _ = try await fixture.client().start(request)
            XCTFail("The first launch response should be lost")
        } catch {
            XCTAssertEqual(error as? LinkedDelegationError, .unavailable)
        }

        fixture.peer.loseNextCancelReply = true
        do {
            _ = try await fixture.client().cancel(request.address, reason: "Stop this task")
            XCTFail("The first cancel response should be lost")
        } catch {
            XCTAssertEqual(error as? LinkedDelegationError, .unavailable)
        }

        let cancelled = try await fixture.client().cancel(request.address, reason: "Changed reason")
        XCTAssertEqual(cancelled.status, .cancelled)
        let observed = try await fixture.client().status(request.address)
        XCTAssertEqual(observed, cancelled)
        XCTAssertEqual(fixture.peer.numberOfLaunchRequests, 1)
        XCTAssertEqual(fixture.peer.lastInterrupt?["stop"] as? Bool, true)
        XCTAssertEqual(fixture.peer.lastInterrupt?["reason"] as? String, "Stop this task")
        XCTAssertEqual(fixture.peer.numberOfCancelRequests, 1)
        let workspace = fixture.peer.lastLaunch?["workspaceStrategy"] as? [String: Any]
        XCTAssertEqual(workspace?["type"] as? String, "root")
        XCTAssertNil(workspace?["baseRef"])
    }

    @MainActor
    func testGrantChecksBeforeLaunchAndPeerIdentityBeforeAuthentication() async throws {
        let fixture = try Fixture()

        for (request, expected) in [
            (fixture.request(projectId: "other-project"), LinkedDelegationError.projectNotGranted),
            (fixture.request(mode: .fullAccess), .modeNotGranted)
        ] {
            do {
                _ = try await fixture.client().start(request)
                XCTFail("Expected the local grant to refuse the request")
            } catch let error as RemoteDelegationRejected {
                XCTAssertEqual(error.localizedDescription, expected.localizedDescription)
            }
        }
        XCTAssertEqual(fixture.peer.numberOfRequests, 0)

        do {
            _ = try await fixture.client(token: nil).start(fixture.request())
            XCTFail("Expected a credential requirement")
        } catch {
            XCTAssertEqual(error as? LinkedDelegationError, .pairingRequired)
        }
        XCTAssertEqual(fixture.peer.numberOfRequests, 0)

        fixture.peer.advertisedIdentity = "another-box"
        do {
            _ = try await fixture.client().start(fixture.request())
            XCTFail("Expected a linked environment identity mismatch")
        } catch let error as RemoteDelegationRejected {
            XCTAssertEqual(error.localizedDescription, LinkedDelegationError.hostIdentityMismatch.localizedDescription)
        }
        XCTAssertEqual(fixture.peer.numberOfAuthenticatedRequests, 0)

        fixture.peer.advertisedIdentity = "build-box"
        fixture.peer.workspaceRoot = "/srv/other"
        do {
            _ = try await fixture.client().start(fixture.request())
            XCTFail("Expected a checkout mismatch")
        } catch let error as RemoteDelegationRejected {
            XCTAssertEqual(error.localizedDescription, LinkedDelegationError.checkoutNotGranted.localizedDescription)
        }
        XCTAssertEqual(fixture.peer.numberOfChildren, 0)
    }

    @MainActor
    func testLocalAgentDelegatesItsRepositoryAndReceivesTheLinkedAgentsReply() async throws {
        let host = try Fixture()
        let app = try DelegatedTaskTests.Fixture(permission: .fullAccess)
        defer { app.close() }
        try app.git(["remote", "add", "origin", "https://github.com/wim/app.git"])
        let (model, worker, prompt) = try app.start()
        model.remoteDelegationClient = host.client()
        host.peer.runStatus = "completed"
        let args: [String: Any] = ["task": "Review the checkout", "isolation": "worktree",
            "target": ["environmentId": "build-box", "providerInstanceId": "codex-box", "driverKind": "codex",
                       "model": "model-box"]]
        let call = try worker.invoke(.delegate, args, turn: prompt)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.delegatedTasks(for: app.parentID).first?.status != .completed && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(worker.result(call)?.error)
        let task = try XCTUnwrap(model.delegatedTasks(for: app.parentID).first)
        XCTAssertEqual(task.status, .completed, task.summary ?? "")
        XCTAssertEqual(task.remoteRequest?.repository, "wim/app")
        XCTAssertEqual(task.remoteRequest?.driverKind, "codex")
        XCTAssertEqual(task.remoteRequest?.delegatedFrom, .init(threadId: app.parentID.uuidString, title: "Parent"))
        XCTAssertEqual(host.peer.lastLaunch?["projectId"] as? String, "repo-box")
        XCTAssertEqual(host.peer.numberOfChildren, 1)
        worker.finish(prompt)
        let delivery = try XCTUnwrap(worker.prompts.last)
        XCTAssertEqual(delivery.queuedID, task.id)
        XCTAssertTrue(delivery.text.contains("The original run's complete reply."))
    }

    @MainActor
    func testThreadLinkOpensAThreadThatExistsAndReportsADeletedOne() async throws {
        let fixture = try Fixture()
        let started = try await fixture.client().start(fixture.request())
        let threadId = try XCTUnwrap(started.child?.threadId)
        let link = try await fixture.client().threadLink(environmentId: "build-box", threadId: threadId)
        XCTAssertEqual(link?.host, fixture.host)
        XCTAssertEqual(link?.path, "/threads/build-box/\(threadId)")
        let deleted = try await fixture.client().threadLink(environmentId: "build-box", threadId: "deleted-thread")
        XCTAssertNil(deleted)
        do {
            _ = try await fixture.client().threadLink(environmentId: "elsewhere", threadId: threadId)
            XCTFail("An environment missing from linked-environments.json cannot open threads")
        } catch {
            XCTAssertEqual(error as? LinkedDelegationError, .environmentNotConfigured)
        }
    }

    @MainActor
    func testInheritedAccessIsCappedByTheConfiguredLink() async throws {
        let fixture = try Fixture()
        var request = fixture.request(mode: .fullAccess)
        request.inheritsRuntimeMode = true
        let started = try await fixture.client().start(request)
        XCTAssertEqual(started.status, .running)
        XCTAssertNil(fixture.peer.lastLaunch?["runtimeMode"])
        XCTAssertEqual(fixture.peer.numberOfChildren, 1)
    }

    @MainActor
    func testPeerPairingAndCapabilitiesUseTheGrantedMode() async throws {
        let fixture = try Fixture()
        let environment = try XCTUnwrap(LinkedEnvironmentConfiguration.load(from: fixture.root).first)
        let credential = try await fixture.http().pair(environment: environment, code: "fixture-pairing-code")
        XCTAssertEqual(credential.sessionId, "test-grant")
        XCTAssertTrue(fixture.peer.completedPairing)

        let capabilities = try await fixture.client(token: credential.token).capabilities(environmentId: environment.environmentId, search: "model-box")
        XCTAssertEqual(capabilities.isolationModes, [.shared, .worktree])
        let provider = try XCTUnwrap(capabilities.providers.first)
        XCTAssertEqual(provider.providerInstanceId, "codex-box")
        XCTAssertEqual(provider.runtimeModes, [.approvalRequired])
        XCTAssertEqual(provider.interactionModes, [.default, .plan])
        let model = try XCTUnwrap(provider.models.first)
        XCTAssertEqual(model.options.first?.currentValue, .choice("high"))
    }

    private final class Fixture {
        let root: URL
        let peer = FakePeer()
        let host = UUID().uuidString.lowercased() + ".test"

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("""
            [{
              "environmentId": "build-box",
              "label": "Build box",
              "origin": "https://\(host)/",
              "maximumRuntimeMode": "approval-required",
              "projects": [{
                "projectId": "repo-box",
                "workspaceRoot": "/srv/app",
                "repository": "wim/app",
                "allowSharedCheckout": true,
                "worktree": { "baseRef": "origin/main", "startFromOrigin": true }
              }]
            }]
            """.utf8).write(to: root.appendingPathComponent("linked-environments.json"))
            PeerProtocol.peers.withLock { $0[host] = peer }
        }

        deinit {
            PeerProtocol.peers.withLock { $0[host] = nil }
            try? FileManager.default.removeItem(at: root)
        }

        func http() -> LinkedEnvironmentHTTP {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PeerProtocol.self]
            return LinkedEnvironmentHTTP(configuration: configuration)
        }

        @MainActor
        func client(token: String? = FakePeer.token) -> LinkedDelegationClient {
            LinkedDelegationClient(root: root, http: http(), readCredential: { _ in token })
        }

        func request(address: RemoteDelegationAddress? = nil, projectId: String? = nil,
                     isolation: DelegationIsolation = .shared, mode: DelegationRuntimeMode = .approvalRequired)
            -> RemoteDelegationStart {
            .init(address: address ?? .init(environmentId: "build-box", taskId: UUID()),
                  projectId: projectId, repository: "wim/app", providerInstanceId: "codex-box", model: "model-box",
                  options: ["effort": .choice("high")],
                  task: "Read literal $HOME and `git status` in the test fixture.", title: "Test task",
                  role: nil, isolation: isolation, runtimeMode: mode, interactionMode: .plan)
        }
    }
}

private final class PeerProtocol: URLProtocol {
    static let peers = OSAllocatedUnfairLock(initialState: [String: FakePeer]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let peer = Self.peers.withLock({ $0[url.host ?? ""] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let reply = try peer.reply(to: request, url: url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1",
                                                        headerFields: reply.headers))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private final class FakePeer {
    typealias Reply = (status: Int, headers: [String: String], body: Data)
    static let token = base64URL(Data(#"{"kind":"session","sid":"test-grant","method":"bearer-access-token","plk":1}"#.utf8))
        + ".fixture_signature"

    var advertisedIdentity = "build-box"
    var workspaceRoot = "/srv/app"
    var runStatus = "running"
    var continuationStatus: String?
    var loseNextLaunchReply = false
    var loseNextCancelReply = false
    private(set) var numberOfRequests = 0
    private(set) var numberOfAuthenticatedRequests = 0
    private(set) var numberOfLaunchRequests = 0
    private(set) var numberOfCancelRequests = 0
    private(set) var lastLaunch: [String: Any]?
    private(set) var lastInterrupt: [String: Any]?
    private(set) var completedPairing = false
    private var threadIds = Set<String>()
    private var challenge: String?
    private var sessions = Set<String>()
    private let lock = NSLock()

    var numberOfChildren: Int { lock.withLock { threadIds.count } }

    func reply(to request: URLRequest, url: URL) throws -> Reply {
        try lock.withLock {
            numberOfRequests += 1
            if request.value(forHTTPHeaderField: "Authorization") != nil { numberOfAuthenticatedRequests += 1 }
            switch url.path {
            case "/.well-known/t3/environment":
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                return try json(["environmentId": advertisedIdentity,
                                 "capabilities": ["mcpModeLimitHeader": true, "linkFence": true]])
            case "/oauth/mcp/register":
                let body = try readJSON(request)
                XCTAssertEqual(body["software_id"] as? String, "t3code-peer-link")
                return try json(["client_id": "my-client"], status: 201)
            case "/oauth/mcp/decision":
                let body = try readJSON(request)
                let decision = try XCTUnwrap(body["decision"] as? [String: String])
                let authorization = try XCTUnwrap(body["authorization"] as? [String: String])
                XCTAssertEqual(decision["_tag"], "pairing-code")
                XCTAssertEqual(decision["access"], "approval-required")
                XCTAssertEqual(decision["code"], "fixture-pairing-code")
                XCTAssertEqual(authorization["code_challenge_method"], "S256")
                XCTAssertEqual(authorization["resource"], "https://\(url.host ?? "")/mcp")
                challenge = authorization["code_challenge"]
                let state = try XCTUnwrap(authorization["state"])
                return try json(["redirectTo": "http://127.0.0.1/t3code-peer-link?code=exchange-code&state=\(state)"])
            case "/oauth/mcp/token":
                let data = try requestBody(request)
                let form = URLComponents(string: "?\(String(decoding: data, as: UTF8.self))")?.queryItems ?? []
                let verifier = try XCTUnwrap(form.first { $0.name == "code_verifier" }?.value)
                XCTAssertEqual(challenge, Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))))
                XCTAssertEqual(form.first { $0.name == "code" }?.value, "exchange-code")
                completedPairing = true
                return try json(["access_token": Self.token])
            case "/mcp":
                return try mcp(request)
            default:
                return (404, [:], Data())
            }
        }
    }

    private func mcp(_ request: URLRequest) throws -> Reply {
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.token)" else {
            return (401, [:], Data())
        }
        XCTAssertTrue(request.value(forHTTPHeaderField: "T3-Mode-Limit")?.hasPrefix("approval-required/") == true)
        let sessionId = request.value(forHTTPHeaderField: "MCP-Session-Id")
        if request.httpMethod == "DELETE" {
            if let sessionId { sessions.remove(sessionId) }
            return (200, [:], Data())
        }
        let body = try readJSON(request)
        if body["method"] as? String == "initialize" {
            let session = UUID().uuidString
            sessions.insert(session)
            return try json(["jsonrpc": "2.0", "id": 0, "result": ["protocolVersion": "2025-06-18"]],
                            headers: ["MCP-Session-Id": session])
        }
        guard let sessionId, sessions.contains(sessionId) else { return (404, [:], Data()) }
        if body["method"] as? String == "notifications/initialized" { return (202, [:], Data()) }
        let params = try XCTUnwrap(body["params"] as? [String: Any])
        let args = try XCTUnwrap(params["arguments"] as? [String: Any])
        switch params["name"] as? String {
        case "orchestrator_capabilities":
            XCTAssertEqual(args["search"] as? String, "model-box")
            return try tool([
                "runtimeMode": "approval-required", "interactionMode": "default",
                "providers": [[
                    "providerInstanceId": "codex-box", "driverKind": "codex", "displayName": "Codex on Box",
                    "canRunChildTask": true, "runtimeModes": ["approval-required", "full-access"],
                    "models": [["id": "model-box", "options": [["id": "effort", "values": ["low", "high"], "default": "high"]]]]
                ]]
            ])
        case "t3_project_read":
            XCTAssertEqual(args["projectId"] as? String, "repo-box")
            return try tool(["id": "repo-box", "workspaceRoot": workspaceRoot])
        case "t3_thread_launch":
            numberOfLaunchRequests += 1
            lastLaunch = args
            let key = try XCTUnwrap(args["clientRequestId"] as? String)
            let namespace = try JSONSerialization.data(withJSONObject: ["client:test-grant", key])
            let hex = SHA256.hash(data: namespace).map { String(format: "%02x", $0) }.joined()
            let threadId = "mcp:launch:\(hex)"
            threadIds.insert(threadId)
            if loseNextLaunchReply {
                loseNextLaunchReply = false
                throw URLError(.networkConnectionLost)
            }
            return try tool(["threadId": threadId, "projectId": "repo-box", "runId": "run-1"])
        case "t3_thread_read":
            let threadId = try XCTUnwrap(args["threadId"] as? String)
            guard threadIds.contains(threadId) else {
                return try tool(["code": "thread_not_found"], isError: true)
            }
            return try threadRead(threadId: threadId, args: args)
        case "t3_thread_wait":
            XCTAssertEqual(args["runId"] as? String, "run-1")
            XCTAssertEqual(args["untilDelegatedWorkSettled"] as? Bool, true)
            if let continuationStatus, runStatus == "completed" {
                return try tool(["threadId": try XCTUnwrap(args["threadId"] as? String), "runId": "run-1",
                                 "status": runStatus, "timedOut": continuationStatus != "completed",
                                 "resultRun": ["runId": "continuation", "status": continuationStatus]])
            }
            return try tool(["threadId": try XCTUnwrap(args["threadId"] as? String),
                             "runId": continuationStatus == nil ? "run-1" : "continuation",
                             "status": continuationStatus ?? runStatus, "timedOut": continuationStatus == "running"])
        case "t3_thread_interrupt":
            numberOfCancelRequests += 1
            lastInterrupt = args
            XCTAssertNil(args["runId"])
            XCTAssertEqual(args["stop"] as? Bool, true)
            runStatus = "cancelled"
            if loseNextCancelReply {
                loseNextCancelReply = false
                throw URLError(.networkConnectionLost)
            }
            return try tool(["threadId": try XCTUnwrap(args["threadId"] as? String), "runId": "run-1"])
        default:
            XCTFail("Unexpected MCP method")
            return (400, [:], Data())
        }
    }

    private func threadRead(threadId: String, args: [String: Any]) throws -> Reply {
        var items: [[String: Any]] = []
        var hasMore = false
        let replyRun = continuationStatus == nil ? "run-1" : "continuation"
        if (continuationStatus ?? runStatus) == "completed" {
            if args["itemId"] as? String == "reply" {
                let first = args["textOffset"] as? Int == 0
                items = [item(id: "reply", run: replyRun, text: first ? "The original " : "run's complete reply.",
                              nextOffset: first ? 13 : nil)]
            } else if args["limit"] as? Int == 100 {
                hasMore = args["afterPosition"] as? Int == -1
                items = hasMore
                    ? [item(id: "reply", run: replyRun, text: "T", nextOffset: 1)]
                    : [item(id: "other", run: "run-2", text: "A later unrelated reply.", nextOffset: nil)]
            }
        }
        var runs: [[String: Any]] = [
            ["runId": "run-2", "ordinal": 2, "status": "completed", "providerInstanceId": "other", "model": "other"],
            ["runId": "run-1", "ordinal": 1, "status": runStatus,
             "providerInstanceId": "codex-box", "model": "model-box", "executedModel": "model-reported"]
        ]
        if let continuationStatus {
            runs.append(["runId": "continuation", "ordinal": 3, "status": continuationStatus,
                         "providerInstanceId": "codex-box", "model": "model-box"])
        }
        return try tool([
            "thread": ["threadId": threadId, "projectId": "repo-box", "pendingRequestCount": 0], "recentRuns": runs,
            "items": items, "hasMore": hasMore, "nextPosition": 42
        ])
    }

    private func item(id: String, run: String, text: String, nextOffset: Int?) -> [String: Any] {
        var item: [String: Any] = ["itemId": id, "runId": run, "type": "assistant_message",
                                  "text": text, "textTruncated": nextOffset != nil]
        item["nextTextOffset"] = nextOffset
        return item
    }

    private func tool(_ value: [String: Any], isError: Bool = false) throws -> Reply {
        let content = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        let response: [String: Any] = [
            "jsonrpc": "2.0", "id": 1,
            "result": ["isError": isError, "content": [["type": "text", "text": content]]]
        ]
        let data = try JSONSerialization.data(withJSONObject: response)
        return (200, ["Content-Type": "text/event-stream"],
                Data(("event: message\r\ndata: " + String(decoding: data, as: UTF8.self) + "\r\n\r\n").utf8))
    }

    private func json(_ value: [String: Any], status: Int = 200, headers: [String: String] = [:]) throws -> Reply {
        (status, headers.merging(["Content-Type": "application/json"]) { existing, _ in existing },
         try JSONSerialization.data(withJSONObject: value))
    }

    private func readJSON(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: requestBody(request)) as? [String: Any])
    }

    private func requestBody(_ request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        let stream = try XCTUnwrap(request.httpBodyStream)
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 1_024)
        var data = Data()
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

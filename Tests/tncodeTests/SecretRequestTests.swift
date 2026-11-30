import Darwin
import XCTest
@testable import tncode

@MainActor
final class SecretRequestTests: XCTestCase {
    func testPiSecretCardsDecodeAsQuestionsWithInputs() throws {
        let scope = AgentQuestionScope(threadID: UUID(), turnID: UUID(), requestID: UUID())
        let event = try decode("""
        {"type": "agentQuestion", "scope": \(try json(scope)), "secret": {
          "label": "App Store Connect sign-in", "reason": "Upload a build", "url": "https://appleid.apple.com/",
          "fields": [{"name": "email", "label": "Email", "secret": false}, {"name": "password", "label": "Password"}]
        }}
        """)
        guard case let .agentQuestion(request) = event, let secret = request.secret else {
            return XCTFail("Expected a secret card, got \(event)")
        }
        XCTAssertEqual(request.scope, scope)
        XCTAssertTrue(request.questions.isEmpty)
        XCTAssertEqual(secret.url, URL(string: "https://appleid.apple.com/"))
        XCTAssertEqual(secret.inputs.map(\.id), ["email", "password"])
        XCTAssertEqual(secret.inputs.map(\.secret), [false, true])
        XCTAssertNil(secret.answer(["email": "you@example.com", "password": "  "]))
        XCTAssertEqual(secret.answer(["email": " you@example.com ", "password": "hunter2"]), ["you@example.com", "hunter2"])

        let single = try decode("""
        {"type": "agentQuestion", "scope": \(try json(scope)),
         "secret": {"label": "Pairing code", "reason": "adb pair", "url": "file:///etc/passwd"}}
        """)
        guard case let .agentQuestion(pairing) = single, let code = pairing.secret else { return XCTFail("\(single)") }
        XCTAssertNil(code.url)
        XCTAssertEqual(code.inputs, [SecretRequest.Input(id: "", label: "Pairing code", placeholder: "Paste the secret",
                                                         secret: true)])

        XCTAssertThrowsError(try decode("""
        {"type": "agentQuestion", "scope": \(try json(scope)), "secret": {"label": "Login", "reason": "Sign in",
          "fields": [{"name": "user", "label": "User"}, {"name": "user", "label": "Again"}]}}
        """))
    }

    func testSecretFilesAreOwnerOnlyAndLastADay() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = SecretFiles(directory: root.appendingPathComponent("secrets", isDirectory: true))
        let paths = try files.write(["hunter2", "日本語のパスワード"])
        XCTAssertEqual(paths.count, 2)
        XCTAssertEqual(try String(contentsOfFile: paths[0], encoding: .utf8), "hunter2")
        XCTAssertEqual(try String(contentsOfFile: paths[1], encoding: .utf8), "日本語のパスワード")
        XCTAssertEqual(permissions(files.directory.path), 0o700)
        for path in paths {
            XCTAssertEqual(permissions(path), 0o600)
            XCTAssertEqual(URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL,
                           files.directory.standardizedFileURL)
        }

        // A day-old file goes; a newer one and anything the card did not write stay.
        let other = files.directory.appendingPathComponent("notes.txt").path
        try Data("keep".utf8).write(to: URL(fileURLWithPath: other))
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-SecretFiles.lifetime - 60)],
                                              ofItemAtPath: paths[0])
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60 * 60)], ofItemAtPath: paths[1])
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-SecretFiles.lifetime - 60)],
                                              ofItemAtPath: other)
        files.sweep(now: now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths[0]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths[1]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other))

        // A folder another program loosened is closed again before the next value is written.
        XCTAssertEqual(chmod(files.directory.path, 0o755), 0)
        _ = try files.write(["again"])
        XCTAssertEqual(permissions(files.directory.path), 0o700)
    }

    func testSavingACardSendsPathsAndTheValueStaysInTheFile() throws {
        let fixture = try SecretFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        let scope = try fixture.ask(model, SecretRequest(label: "sudo password", reason: "Restart a service"))
        XCTAssertEqual(model.pendingAgentQuestion?.request.secret?.label, "sudo password")

        // A count that does not match the card is ignored.
        model.saveSecret(["one", "two"], for: scope)
        XCTAssertNil(fixture.worker.lastReply)

        model.saveSecret(["hunter2"], for: scope)
        let reply = try XCTUnwrap(fixture.worker.lastReply)
        XCTAssertFalse(reply.contains("hunter2"))
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
        XCTAssertEqual(sent["type"] as? String, "agentQuestionResult")
        XCTAssertEqual(sent["decision"] as? String, "save")
        let files = try XCTUnwrap(sent["files"] as? [String])
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(try String(contentsOfFile: files[0], encoding: .utf8), "hunter2")
        XCTAssertTrue(files[0].hasPrefix(model.secretFiles.directory.path + "/"))
        XCTAssertEqual(model.pendingAgentQuestion?.submitting, true)

        // A second save while the first is on its way writes nothing more.
        model.saveSecret(["again"], for: scope)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: model.secretFiles.directory.path).count, 1)

        fixture.worker.emit(.agentQuestionEnded(try decodeEnd(scope, status: "answered")))
        fixture.worker.emit(.notice(PiNotice(level: .info, code: .secretSaved, text: "sudo password")))
        XCTAssertNil(model.pendingAgentQuestion)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.threadNotices[fixture.thread]?.map(\.notice.message),
                       ["sudo password · Saved securely and kept private"])
    }

    func testDecliningSendsNoFilesAndAnEndedCardLeavesTheTurnRunning() throws {
        let fixture = try SecretFixture()
        defer { fixture.cleanUp() }
        let model = fixture.open()
        let login = SecretRequest(label: "Login", reason: "Sign in", fields: [
            .init(name: "email", label: "Email", secret: false), .init(name: "password", label: "Password"),
        ])
        let declined = try fixture.ask(model, login)
        model.respond(to: declined, with: .decline)
        let reply = try XCTUnwrap(fixture.worker.lastReply)
        XCTAssertTrue(reply.contains("\"decision\":\"decline\""))
        XCTAssertFalse(reply.contains("files"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.secretFiles.directory.path))
        fixture.worker.emit(.agentQuestionEnded(try decodeEnd(declined, status: "declined")))
        fixture.worker.emit(.notice(PiNotice(level: .info, code: .secretDeclined, text: "Login")))

        // A card that ran out of time ends as cancelled: the turn keeps running, unlike an expired question.
        let timedOut = try fixture.ask(model, login)
        fixture.worker.emit(.agentQuestionEnded(try decodeEnd(timedOut, status: "cancelled")))
        fixture.worker.emit(.notice(PiNotice(level: .info, code: .secretEnded, text: "Login")))
        XCTAssertNil(model.pendingAgentQuestion)
        XCTAssertEqual(model.phase, .running)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.threadNotices[fixture.thread]?.map(\.notice.message),
                       ["Login · Declined", "Login · Request ended"])
    }

    private func decode(_ text: String) throws -> PiEvent {
        try JSONDecoder().decode(PiEvent.self, from: Data(text.utf8))
    }

    private func json(_ scope: AgentQuestionScope) throws -> String {
        String(decoding: try JSONEncoder().encode(scope), as: UTF8.self)
    }

    private func decodeEnd(_ scope: AgentQuestionScope, status: String) throws -> AgentQuestionEnd {
        try JSONDecoder().decode(AgentQuestionEnd.self, from: Data("""
        {"scope": \(try json(scope)), "status": "\(status)"}
        """.utf8))
    }

    private func permissions(_ path: String) -> mode_t {
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        return info.st_mode & 0o777
    }
}

@MainActor
private final class SecretFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let thread = UUID()
    let project = UUID()
    private(set) var worker = SecretWorker()

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("""
        {
          "projects": [{
            "id": "\(project)", "path": "\(root.path)", "title": "Fixture", "allowEdits": false,
            "selectedConversation": "\(thread)", "conversations": [{"id": "\(thread)", "title": "Secrets", "archived": false}]
          }],
          "selectedProject": "\(project)",
          "model": {"provider": "local", "model": "fixture", "endpoint": "http://127.0.0.1:12345/v1", "contextWindow": 8192}
        }
        """.utf8).write(to: root.appendingPathComponent("workspace.json"))
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    func open() -> WorkspaceModel {
        let model = WorkspaceModel(root: root, keychainService: "dev.tncode.secret.fixture",
                                   credentialExists: { _ in true }, readCredential: { _ in "fixture-key" },
                                   makeProcess: { _, _ in
            self.worker = SecretWorker()
            return self.worker
        })
        model.connect()
        worker.emit(.ready([]))
        return model
    }

    /// Starts a turn and opens a secret card in it.
    func ask(_ model: WorkspaceModel, _ secret: SecretRequest) throws -> AgentQuestionScope {
        if model.phase != .running {
            model.draft = "Needs a secret"
            model.send()
        }
        let prompt = try XCTUnwrap(worker.commands.compactMap { $0 as? SendPrompt }.last)
        let scope = AgentQuestionScope(threadID: thread, turnID: prompt.turnID, requestID: UUID())
        worker.emit(.agentQuestion(AgentQuestionRequest(scope: scope, questions: [], secret: secret)))
        return scope
    }
}

private final class SecretWorker: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private(set) var commands: [any Encodable] = []

    /// The last question reply, as the JSON line Pi would read.
    var lastReply: String? {
        commands.compactMap { $0 as? AgentQuestionReply }.last
            .flatMap { try? JSONEncoder().encode($0) }
            .map { String(decoding: $0, as: UTF8.self) }
    }

    func send(_ command: any Encodable) throws { commands.append(command) }
    func close() {
        onEvent = nil
        onClose = nil
    }
    func emit(_ event: PiEvent) { onEvent?(event) }
}

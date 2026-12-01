import XCTest
@testable import tncode

final class TranscriptSnapshotTests: XCTestCase {
    @MainActor
    func testReopeningAThreadShowsItsMessagesBeforeItsWorkerIsReady() throws {
        let fixture = try SnapshotFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model()
        defer { model.shutdown() }
        model.connect()
        fixture.worker.emit(.ready(fixture.first))
        model.selectConversation(fixture.other, in: fixture.project)
        XCTAssertTrue(model.messages.isEmpty)
        fixture.worker.emit(.ready(fixture.second))

        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertEqual(model.messages.map(\.id), fixture.first.map(\.id))
        XCTAssertFalse(model.canStartSideChat)
        XCTAssertFalse(model.canForkResponse(fixture.first[1]))
        fixture.worker.emit(.ready(fixture.first))
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.messages.map(\.id), fixture.first.map(\.id))
        XCTAssertTrue(model.canStartSideChat)
        XCTAssertTrue(model.canForkResponse(fixture.first[1]))
    }

    @MainActor
    func testARelaunchShowsTheSavedTranscriptBeforeItsWorkerIsReady() throws {
        let fixture = try SnapshotFixture()
        defer { fixture.cleanUp() }
        do {
            let model = fixture.model()
            model.connect()
            fixture.worker.emit(.ready(fixture.first))
            model.shutdown()
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: fixture.snapshot(of: fixture.thread).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let relaunched = fixture.model()
        defer { relaunched.shutdown() }
        relaunched.connect()
        XCTAssertEqual(relaunched.phase, .connecting)
        XCTAssertEqual(relaunched.messages.map(\.id), fixture.first.map(\.id))
        XCTAssertEqual(relaunched.messages.map(\.text), fixture.first.map(\.text))
        XCTAssertEqual(relaunched.messages.map(\.canFork), fixture.first.map(\.canFork))
        XCTAssertEqual(relaunched.messages.first?.attachments?.map(\.id), [fixture.image.id])
        XCTAssertEqual(relaunched.messages.first?.attachments?.first?.hasImage, true)
        fixture.worker.emit(.ready(fixture.first))
        XCTAssertEqual(relaunched.phase, .ready)
        XCTAssertEqual(relaunched.messages.map(\.id), fixture.first.map(\.id))
    }

    @MainActor
    func testTheWorkersHistoryReplacesTheSnapshotAndOpensNextTime() throws {
        let fixture = try SnapshotFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model()
        defer { model.shutdown() }
        model.connect()
        fixture.worker.emit(.ready(fixture.first))
        model.selectConversation(fixture.other, in: fixture.project)
        fixture.worker.emit(.ready(fixture.second))
        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertEqual(model.messages.map(\.id), fixture.first.map(\.id))

        let rewritten = [fixture.first[0], ChatMessage(id: "rewritten-reply", role: .assistant, text: "A newer plan")]
        fixture.worker.emit(.ready(rewritten))
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.messages.map(\.id), rewritten.map(\.id))

        model.selectConversation(fixture.other, in: fixture.project)
        XCTAssertEqual(model.messages.map(\.id), fixture.second.map(\.id))
        fixture.worker.emit(.ready(fixture.second))
        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertEqual(model.messages.map(\.id), rewritten.map(\.id))
    }

    @MainActor
    func testATurnThatEndsInTheBackgroundOpensWithItsReply() throws {
        let fixture = try SnapshotFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model()
        defer { model.shutdown() }
        model.connect()
        fixture.worker.emit(.ready(fixture.first))
        model.draft = "Keep going"
        model.send()
        let prompt = try XCTUnwrap(fixture.worker.prompts.last)
        let parked = fixture.worker
        model.selectConversation(fixture.other, in: fixture.project)
        XCTAssertTrue(model.hasBackgroundTurn(fixture.thread))
        fixture.worker.emit(.ready(fixture.second))

        let finished = fixture.first + [
            ChatMessage(id: "background-user", role: .user, text: prompt.text),
            ChatMessage(id: "background-reply", role: .assistant, text: "Kept going", canFork: true),
        ]
        parked.emit(.finished(turnID: prompt.turnID, finished, error: nil))
        XCTAssertFalse(model.hasBackgroundTurn(fixture.thread))
        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertEqual(model.messages.map(\.id), finished.map(\.id))
    }

    @MainActor
    func testAForkDoesNotShowItsSourcesLaterMessages() throws {
        let fixture = try SnapshotFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model()
        defer { model.shutdown() }
        model.connect()
        fixture.worker.emit(.ready(fixture.first))
        let source = fixture.worker
        model.forkResponse(fixture.first[1].id)
        let fork = try XCTUnwrap(source.forks.last)
        try fixture.writeSession(of: fork.threadID)
        source.emit(.forked(threadID: fork.threadID, error: nil))
        XCTAssertEqual(model.conversation?.id, fork.threadID)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertTrue(model.messages.isEmpty)
        let inherited = Array(fixture.first.prefix(2))
        fixture.worker.emit(.ready(inherited))

        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertEqual(model.messages.map(\.id), fixture.first.map(\.id))
        let later = fixture.first + [ChatMessage(id: "source-later", role: .user, text: "Only in the source")]
        fixture.worker.emit(.ready(later))
        model.selectConversation(fork.threadID, in: fixture.project)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertEqual(model.messages.map(\.id), inherited.map(\.id))
    }

    @MainActor
    func testASnapshotBelongsToItsThreadsHistoryFolder() throws {
        let fixture = try SnapshotFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model()
        defer { model.shutdown() }
        model.connect()
        fixture.worker.emit(.ready(fixture.first))
        model.selectConversation(fixture.other, in: fixture.project)
        fixture.worker.emit(.ready(fixture.second))

        // A snapshot copied from another thread's folder is not this thread's transcript.
        let files = FileManager.default
        try files.removeItem(at: fixture.snapshot(of: fixture.other))
        try files.copyItem(at: fixture.snapshot(of: fixture.thread), to: fixture.snapshot(of: fixture.other))
        model.selectConversation(fixture.thread, in: fixture.project)
        fixture.worker.emit(.ready(fixture.first))
        model.selectConversation(fixture.other, in: fixture.project)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertTrue(model.messages.isEmpty)
        fixture.worker.emit(.ready(fixture.second))

        // Removing a thread's history removes its snapshot with it.
        try files.removeItem(at: fixture.history(of: fixture.thread))
        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertTrue(model.messages.isEmpty)
        fixture.worker.emit(.ready([]))
        XCTAssertFalse(files.fileExists(atPath: fixture.snapshot(of: fixture.thread).path))
    }

    @MainActor
    func testAThreadThatFailsToOpenShowsNoSnapshot() throws {
        let fixture = try SnapshotFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model()
        defer { model.shutdown() }
        model.connect()
        fixture.worker.emit(.ready(fixture.first))
        model.selectConversation(fixture.other, in: fixture.project)
        fixture.worker.emit(.ready(fixture.second))
        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertEqual(model.messages.map(\.id), fixture.first.map(\.id))

        fixture.worker.emit(.fatal("The agent could not start."))
        XCTAssertEqual(model.phase, .closed)
        XCTAssertTrue(model.messages.isEmpty)
        XCTAssertEqual(model.error, "The agent could not start.")
    }

    @MainActor
    func testAnEarlyHistoryShowsWhileTheWorkerOpensAndConfirmsASendOnce() throws {
        let fixture = try SnapshotFixture()
        defer { fixture.cleanUp() }
        let submission = UUID()
        do {
            let store = try WorkspaceStore(root: fixture.root)
            var saved = try store.load()
            saved.projects[0].conversations[0].composerText = "Ship it"
            saved.projects[0].conversations[0].composerSubmission = .init(previousUserMessageID: "first-reply",
                                                                          id: submission)
            try store.save(saved)
        }
        let model = fixture.model()
        defer { model.shutdown() }
        model.connect()
        XCTAssertTrue(model.messages.isEmpty)
        var history = fixture.first
        history[2].submissionID = submission

        fixture.worker.emit(.history(history))
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertEqual(model.messages.map(\.id), history.map(\.id))
        XCTAssertNil(model.conversation?.composerSubmission)
        XCTAssertEqual(model.draft, "")
        XCTAssertFalse(model.canForkResponse(history[1]))
        fixture.worker.emit(.ready(history))
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.messages.map(\.id), history.map(\.id))
        XCTAssertNil(model.conversation?.composerSubmission)
        XCTAssertEqual(model.draft, "")
        XCTAssertTrue(model.canForkResponse(history[1]))
    }

    @MainActor
    func testAnEarlyHistoryReplacesTheSnapshotWhileTheWorkerOpens() throws {
        let fixture = try SnapshotFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model()
        defer { model.shutdown() }
        model.connect()
        fixture.worker.emit(.ready(fixture.first))
        model.selectConversation(fixture.other, in: fixture.project)
        fixture.worker.emit(.ready(fixture.second))
        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertEqual(model.messages.map(\.id), fixture.first.map(\.id))

        let longer = fixture.first + [ChatMessage(id: "first-later", role: .user, text: "One more thing")]
        fixture.worker.emit(.history(longer))
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertEqual(model.messages.map(\.id), longer.map(\.id))
        fixture.worker.emit(.ready(longer))
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.messages.map(\.id), longer.map(\.id))
    }

    @MainActor
    func testSentImagesAskedForWhileTheWorkerOpensLoadOnceItIsReady() async throws {
        let fixture = try SnapshotFixture()
        defer { fixture.cleanUp() }
        let model = fixture.model()
        defer { model.shutdown() }
        model.connect()
        fixture.worker.emit(.ready(fixture.first))
        model.selectConversation(fixture.other, in: fixture.project)
        fixture.worker.emit(.ready(fixture.second))
        model.selectConversation(fixture.thread, in: fixture.project)
        XCTAssertEqual(model.phase, .connecting)

        let worker = fixture.worker
        let load = Task { @MainActor in
            await model.readSentImage(threadID: fixture.thread, messageID: fixture.first[0].id,
                                      attachmentID: fixture.image.id)
        }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(worker.reads.isEmpty)
        worker.emit(.ready(fixture.first))
        let read = try XCTUnwrap(worker.reads.first)
        XCTAssertEqual(worker.reads.count, 1)
        XCTAssertEqual(read.attachmentID, fixture.image.id)
        let payload = ComposerAttachment.Payload(mimeType: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47]))
        worker.emit(.sentAttachment(requestID: read.requestID, payload))
        let loaded = await load.value
        XCTAssertEqual(loaded, payload)
    }
}

@MainActor
private final class SnapshotFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let project = UUID()
    let thread = UUID()
    let other = UUID()
    let key = UUID().uuidString
    let image = SentAttachment(id: UUID(), name: "plan.png", mimeType: "image/png", hasImage: true)
    private(set) var worker = SnapshotWorker()

    var first: [ChatMessage] {
        [
            ChatMessage(id: "first-user", role: .user, text: "Plan the release", attachments: [image]),
            ChatMessage(id: "first-reply", role: .assistant, text: "Here is the plan", canFork: true),
            ChatMessage(id: "first-follow-up", role: .user, text: "Ship it"),
            ChatMessage(id: "first-done", role: .assistant, text: "Shipped", canFork: true),
        ]
    }
    let second = [
        ChatMessage(id: "second-user", role: .user, text: "Another question"),
        ChatMessage(id: "second-reply", role: .assistant, text: "Another answer", canFork: true),
    ]

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try Data("""
        {
          "projects": [{
            "id": "\(project)", "path": "\(root.path)", "title": "Fixture", "allowEdits": false,
            "selectedConversation": "\(thread)", "conversations": [
              {"id": "\(thread)", "title": "Release", "archived": false},
              {"id": "\(other)", "title": "Other thread", "archived": false}
            ]
          }],
          "selectedProject": "\(project)",
          "model": {"provider": "local", "model": "fixture", "endpoint": "http://127.0.0.1:12345/v1", "contextWindow": 8192}
        }
        """.utf8).write(to: root.appendingPathComponent("workspace.json"))
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }

    func model() -> WorkspaceModel {
        WorkspaceModel(root: root, keychainService: "dev.tncode.snapshot.fixture", credentialExists: { _ in true },
                       readCredential: { [key] _ in key }, makeProcess: { _, _ in
            self.worker = SnapshotWorker()
            return self.worker
        })
    }

    func history(of thread: UUID) -> URL {
        WorkspaceStore.historyComponents(project: project, conversation: thread).reduce(root) {
            $0.appendingPathComponent($1, isDirectory: true)
        }
    }

    func snapshot(of thread: UUID) -> URL {
        history(of: thread).appendingPathComponent(TranscriptSnapshot.fileName)
    }

    /// What Pi writes for a fork before it reports `forked`.
    func writeSession(of thread: UUID) throws {
        try Data("Fixture session".utf8).write(to: history(of: thread).appendingPathComponent(thread.uuidString + ".jsonl"))
    }
}

@MainActor
private final class SnapshotWorker: PiConnection {
    var onEvent: ((PiEvent) -> Void)?
    var onClose: (() -> Void)?
    private(set) var forks: [ForkConversation] = []
    private(set) var prompts: [SendPrompt] = []
    private(set) var reads: [ReadSentAttachment] = []

    func send(_ command: any Encodable) throws {
        switch command {
        case let open as OpenConversation:
            // worker.mjs and agent-worker.mjs make the history folder before they report any history.
            try FileManager.default.createDirectory(atPath: open.sessionDir, withIntermediateDirectories: true)
        case let fork as ForkConversation: forks.append(fork)
        case let prompt as SendPrompt: prompts.append(prompt)
        case let read as ReadSentAttachment: reads.append(read)
        default: break
        }
    }

    func close() {
        onEvent = nil
        onClose = nil
    }

    func emit(_ event: PiEvent) { onEvent?(event) }
}

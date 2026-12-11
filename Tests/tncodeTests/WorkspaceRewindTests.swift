import Foundation
import XCTest
@testable import tncode

final class WorkspaceRewindTests: XCTestCase {
    func testInstallReplacesActiveHistoryAndKeepsAuxiliaryFiles() throws {
        let fixture = try Fixture()
        let piFile = fixture.thread.uuidString + ".jsonl"
        try fixture.write("old", piFile)
        try fixture.write("other history", "past.jsonl")
        try fixture.write("previous transcript", "messages.ndjson")
        try fixture.write("previous thread", "agent-thread.json")
        try fixture.write("legacy thread", "codex-thread.json")
        try fixture.write("stale snapshot", TranscriptSnapshot.fileName)
        try fixture.write("side conversation", "side-chats/conversation.jsonl")
        try fixture.write("widget payload", "widget-files/widget.json")
        try fixture.write("prefix", piFile, in: fixture.stage)
        let context = ThreadContextRecord(provider: .codex)
        let otherThread = UUID()
        try fixture.store.saveContextUsage([fixture.thread: context, otherThread: context])

        try fixture.install { try fixture.saveCommit() }

        XCTAssertEqual(try fixture.read(piFile), "prefix")
        XCTAssertEqual(try fixture.read("side-chats/conversation.jsonl"), "side conversation")
        XCTAssertEqual(try fixture.read("widget-files/widget.json"), "widget payload")
        XCTAssertEqual(try fixture.contents(), [piFile, "side-chats", "widget-files"])
        XCTAssertEqual(fixture.store.loadContextUsage(), [otherThread: context])
        XCTAssertEqual(try fixture.store.load().activeProject?.conversations.first?.lastRewindID, fixture.request)
        try FileManager.default.removeItem(at: fixture.index)
        XCTAssertEqual(try fixture.store.load(restoringPrevious: true).activeProject?.conversations.first?.lastRewindID,
                       fixture.request)
        XCTAssertEqual(try fixture.read(piFile), "prefix")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    func testEmptyStageRemovesExistingNativeHistoryAndSnapshot() throws {
        let fixture = try Fixture()
        try fixture.write("old", "messages.ndjson")
        try fixture.write("old session", "agent-thread.json")
        try fixture.write("stale snapshot", TranscriptSnapshot.fileName)

        try fixture.install { try fixture.saveCommit() }

        XCTAssertEqual(try fixture.contents(), [])
        XCTAssertFalse(fixture.store.hasSavedHistory(project: fixture.project, conversation: fixture.thread))
    }

    func testPersistenceFailureRollsBackOriginalFilesAndRemovesNewFiles() throws {
        let fixture = try Fixture()
        let piFile = fixture.thread.uuidString + ".jsonl"
        try fixture.write("old", piFile)
        try fixture.write("previous transcript", "messages.ndjson")
        try fixture.write("stale snapshot", TranscriptSnapshot.fileName)
        try fixture.write("prefix", "messages.ndjson", in: fixture.stage)
        try fixture.write("new agent session", "agent-thread.json", in: fixture.stage)

        XCTAssertThrowsError(try fixture.install {
            XCTAssertEqual(try fixture.read("messages.ndjson"), "prefix")
            XCTAssertEqual(try fixture.contents(), ["messages.ndjson", "agent-thread.json", fixture.stage.lastPathComponent,
                                                   fixture.backup.lastPathComponent])
            throw CocoaError(.fileWriteNoPermission)
        })

        XCTAssertEqual(try fixture.contents(), [piFile, "messages.ndjson", TranscriptSnapshot.fileName])
        XCTAssertEqual(try fixture.read(piFile), "old")
        XCTAssertEqual(try fixture.read("messages.ndjson"), "previous transcript")
        XCTAssertEqual(try fixture.read(TranscriptSnapshot.fileName), "stale snapshot")
        XCTAssertNil(try fixture.store.load().activeProject?.conversations.first?.lastRewindID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    func testStartupRollsBackAnInterruptedInstall() throws {
        let fixture = try Fixture()
        let piFile = fixture.thread.uuidString + ".jsonl"
        try fixture.write("old", piFile)
        try fixture.write("stale snapshot", TranscriptSnapshot.fileName)
        try fixture.write("prefix", piFile, in: fixture.stage)
        try fixture.journalInstall { rewind, history in
            try FileManager.default.moveItem(at: fixture.history.appendingPathComponent(piFile),
                                             to: fixture.backup.appendingPathComponent(piFile))
        }

        XCTAssertNil(try fixture.store.load().activeProject?.conversations.first?.lastRewindID)
        XCTAssertEqual(try fixture.read(piFile), "old")
        XCTAssertEqual(try fixture.read(TranscriptSnapshot.fileName), "stale snapshot")
        XCTAssertEqual(try fixture.contents(), [piFile, TranscriptSnapshot.fileName])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    func testStartupPreservesOriginalFilenameThatDiffersOnlyInCase() throws {
        let fixture = try Fixture()
        let piFile = fixture.thread.uuidString + ".jsonl"
        let oldFile = piFile.lowercased()
        try fixture.write("old", oldFile)
        try fixture.write("prefix", piFile, in: fixture.stage)
        try fixture.journalInstall { _, _ in }

        XCTAssertNil(try fixture.store.load().activeProject?.conversations.first?.lastRewindID)
        XCTAssertEqual(try fixture.read(oldFile), "old")
        XCTAssertEqual(try fixture.contents(), [oldFile])
    }

    func testStartupFinishesCommittedRewind() throws {
        let fixture = try Fixture()
        let piFile = fixture.thread.uuidString + ".jsonl"
        try fixture.write("old", piFile)
        try fixture.write("prefix", piFile, in: fixture.stage)
        try fixture.journalInstall { try $0.install(in: $1) }
        try fixture.saveCommit()

        XCTAssertEqual(try fixture.store.load().activeProject?.conversations.first?.lastRewindID, fixture.request)
        XCTAssertEqual(try fixture.read(piFile), "prefix")
        XCTAssertEqual(try fixture.contents(), [piFile])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    func testMissingIndexRequiresExplicitRestoreBeforeRecoveringHistory() throws {
        let fixture = try Fixture()
        let piFile = fixture.thread.uuidString + ".jsonl"
        try fixture.write("old", piFile)
        try fixture.write("prefix", piFile, in: fixture.stage)
        try fixture.journalInstall { try $0.install(in: $1) }
        try fixture.saveCommit()
        try FileManager.default.removeItem(at: fixture.index)

        XCTAssertThrowsError(try fixture.store.load()) { error in
            guard case WorkspaceStoreError.invalidIndex(missing: true, canRestore: true, _) = error else {
                return XCTFail("Expected a missing index with a valid backup: \(error)")
            }
        }
        XCTAssertEqual(try fixture.read(piFile), "prefix")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.journal.path))
        XCTAssertNil(try fixture.store.load(restoringPrevious: true).activeProject?.conversations.first?.lastRewindID)
        XCTAssertEqual(try fixture.read(piFile), "old")
        XCTAssertEqual(try fixture.contents(), [piFile])
    }

    func testRejectsSymlinksInStageAndPreservesOriginalHistory() throws {
        let fixture = try Fixture()
        let piFile = fixture.thread.uuidString + ".jsonl"
        try fixture.write("old", piFile)
        let external = fixture.root.appendingPathComponent("other-file")
        try fixture.write("untouched", external.lastPathComponent, in: fixture.root)
        try FileManager.default.createSymbolicLink(at: fixture.stage.appendingPathComponent(piFile),
                                                   withDestinationURL: external)

        XCTAssertThrowsError(try fixture.install { XCTFail("Stage validation should precede persistence") })
        fixture.store.discardStagedRewind(project: fixture.project, thread: fixture.thread, request: fixture.request)

        XCTAssertEqual(try fixture.read(piFile), "old")
        XCTAssertEqual(try String(contentsOf: external, encoding: .utf8), "untouched")
        XCTAssertEqual(try fixture.contents(), [piFile])
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let project = UUID()
        let thread = UUID()
        let request = UUID()
        let store: WorkspaceStore
        let workspace: Workspace
        var history: URL { store.history(project: project, conversation: thread) }
        var target: WorkspaceRewind.Target { .init(project: project, thread: thread, request: request) }
        var stage: URL { history.appendingPathComponent(target.stage, isDirectory: true) }
        var backup: URL { history.appendingPathComponent(target.backup, isDirectory: true) }
        var index: URL { root.appendingPathComponent(WorkspaceStore.indexName) }
        var journal: URL { root.appendingPathComponent(".pending-rewind.json") }

        init() throws {
            store = try WorkspaceStore(root: root)
            let project = Project(id: project, path: "/fixture", title: "Project", conversations: [.init(id: thread, title: "Conversation")],
                                  selectedConversation: thread)
            workspace = Workspace(projects: [project], selectedProject: project.id)
            try store.save(workspace)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func write(_ content: String, _ name: String, in folder: URL? = nil) throws {
            let file = (folder ?? history).appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: file)
        }

        func read(_ name: String) throws -> String {
            try String(contentsOf: history.appendingPathComponent(name), encoding: .utf8)
        }

        func contents() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: history.path))
        }

        func install(_ persist: () throws -> Void) throws {
            try store.installRewind(project: project, thread: thread, request: request, persist: persist)
        }

        func saveCommit() throws {
            var updated = workspace
            updated.projects[0].conversations[0].lastRewindID = request
            try store.save(updated)
        }

        func journalInstall(_ apply: (WorkspaceRewind, Int32) throws -> Void) throws {
            try target.withHistory(in: root) { history in
                let rewind = try WorkspaceRewind(target: target, history: history)
                try rewind.writeJournal(in: history) { try JSONEncoder().encode(rewind).write(to: journal) }
                try apply(rewind, history)
            }
        }
    }
}

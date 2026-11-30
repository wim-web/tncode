import CoreTransferable
import Darwin
import Foundation
import XCTest
@testable import tncode

@MainActor
final class ProjectSourcesTests: XCTestCase {
    func testProjectStartPreferenceAndWelcomePreserveWorkspaceSelection() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let alphaFolder = root.appendingPathComponent("Alpha")
        let betaFolder = root.appendingPathComponent("Beta")
        let startFolder = root.appendingPathComponent("Project Fixtures")
        for folder in [alphaFolder, betaFolder, startFolder] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }

        let alphaID: UUID
        let betaID: UUID
        let betaThread: UUID
        do {
            let model = workspace(in: root)
            XCTAssertTrue(model.showingWelcome)
            model.openFolder()
            XCTAssertEqual(model.projectPicker?.initialPath, "~/")
            model.projectPicker = nil
            XCTAssertTrue(model.showingWelcome)
            XCTAssertTrue(model.projects.isEmpty)
            try model.updateAddProjectBaseDirectory(startFolder.path)
            model.openFolder()
            XCTAssertEqual(model.projectPicker?.initialPath, startFolder.path + "/")
            model.projectPicker = nil
            model.finishWelcome()
            XCTAssertFalse(model.showingWelcome)

            try model.openProject(alphaFolder)
            alphaID = try XCTUnwrap(model.project?.id)
            model.draft = "Alpha's draft"
            try model.openProject(betaFolder)
            betaID = try XCTUnwrap(model.project?.id)
            betaThread = try XCTUnwrap(model.conversation?.id)
            model.draft = "Beta's unfinished message"

            model.openWelcome()
            XCTAssertTrue(model.showingWelcome)
            model.openFolder()
            XCTAssertEqual(model.projectPicker?.initialPath, startFolder.path + "/")
            XCTAssertEqual(model.projectPicker?.browseDirectory.path, startFolder.path)
            model.projectPicker = nil
            model.finishWelcome()
            XCTAssertFalse(model.showingWelcome)
            XCTAssertEqual(model.workspace.selectedProject, betaID)
            XCTAssertEqual(model.conversation?.id, betaThread)
            XCTAssertEqual(model.draft, "Beta's unfinished message")
            XCTAssertTrue(model.terminate())
        }

        let restored = workspace(in: root)
        restored.start()
        XCTAssertFalse(restored.showingWelcome)
        XCTAssertEqual(restored.workspace.addProjectBaseDirectory, startFolder.path)
        XCTAssertEqual(restored.workspace.selectedProject, betaID)
        XCTAssertEqual(restored.conversation?.id, betaThread)
        XCTAssertEqual(restored.draft, "Beta's unfinished message")
        restored.selectProject(alphaID)
        restored.openFolder()
        XCTAssertEqual(restored.projectPicker?.initialPath, startFolder.path + "/")
        XCTAssertEqual(restored.draft, "Alpha's draft")
        restored.projectPicker = nil

        restored.openFolder(relinking: betaID)
        XCTAssertEqual(restored.projectPicker?.initialPath, betaFolder.path)
        restored.projectPicker = nil
        try restored.updateAddProjectBaseDirectory("  ")
        restored.openFolder()
        XCTAssertEqual(restored.projectPicker?.initialPath, "~/")
        XCTAssertEqual(restored.projectPicker?.browseDirectory.path,
                       FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path)
        XCTAssertEqual(restored.workspace.selectedProject, alphaID)
    }

    func testDiscardOnlyRemovesTheOwnedEmptyScratchDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try WorkspaceStore(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let scratch = try store.makeScratchProject(for: Conversation(id: UUID(), title: "New thread"))
        let other = root.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        var stale = scratch
        stale.path = other.path
        store.discardEmptyScratchFolder(stale)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        store.discardEmptyScratchFolder(scratch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch.path))
    }

    func testTypedFolderAndDropReuseTheSameProject() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("Project", isDirectory: true)
        let child = project.appendingPathComponent("Child #1", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let alias = root.appendingPathComponent("Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: child)
        let file = root.appendingPathComponent("notes")
        try Data().write(to: file)
        let dropped = root.appendingPathComponent("Dropped Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: dropped, withIntermediateDirectories: false)
        let model = workspace(in: root)

        try model.openProject(project)
        model.openFolder()
        let request = try XCTUnwrap(model.projectPicker)
        guard case .folder(let badPath) = AddProjectQuery(project.path + "/missing", allowsRemote: true) else {
            return XCTFail("A typed path names a folder")
        }
        do {
            try await model.openProject(.localFolder(badPath), request: request)
            XCTFail("Added a folder that does not exist")
        } catch {}
        XCTAssertEqual(model.project?.path, project.path)

        guard case .folder(let typed) = AddProjectQuery(" \(project.path)/./Child #1/ ", allowsRemote: true) else {
            return XCTFail("A typed path names a folder")
        }
        try await model.openProject(.localFolder(typed), request: request)
        let selected = try XCTUnwrap(model.project)
        let draft = try XCTUnwrap(model.conversation)
        XCTAssertEqual(selected.path, child.path)
        XCTAssertEqual(draft.isDraft, true)

        XCTAssertFalse(try model.openDroppedProjects([file]))
        let provider = NSItemProvider(object: dropped as NSURL)
        let transferred = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: DroppedProjectFolder.self) { continuation.resume(with: $0) }
        }
        XCTAssertTrue(try model.openDroppedProjects([file, transferred.url]))
        XCTAssertEqual(model.project?.path, dropped.path)
        XCTAssertEqual(model.conversation?.isDraft, true)
        XCTAssertTrue(try model.openDroppedProjects([file, alias]))
        XCTAssertEqual(model.projects.count, 3)
        XCTAssertEqual(model.project?.id, selected.id)
        XCTAssertEqual(model.conversation?.id, draft.id)

        let data = try Data(contentsOf: root.appendingPathComponent("workspace/workspace.json"))
        let saved = try JSONDecoder().decode(Workspace.self, from: data)
        XCTAssertEqual(saved.selectedProject, selected.id)
        XCTAssertEqual(saved.projects.first { $0.id == selected.id }?.selectedConversation, draft.id)
    }

    func testGhqCloneRegistersTheCheckoutAndReopensItsDraft() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try await makeCloneSource(in: root)
        let ghq = try FakeGhq(in: root, source: source)
        let remote = try XCTUnwrap(GhqRemote.parse("git@github.com:fixture/Sample-remote.git"))
        let destination = ghq.folder("github.com/fixture/Sample-remote")
        let projectID: UUID
        let draftID: UUID
        do {
            let model = workspace(in: root, ghq: ghq)
            let empty = try await model.ghqCatalog()
            XCTAssertEqual(empty?.repositories, [])
            XCTAssertEqual(empty?.destination(of: remote), destination.path)
            model.openFolder()
            let request = try XCTUnwrap(model.projectPicker)

            try await model.openProject(.ghq(remote), request: request)

            let project = try XCTUnwrap(model.project)
            let draft = try XCTUnwrap(model.conversation)
            projectID = project.id
            draftID = draft.id
            XCTAssertEqual(project.title, "Sample-remote")
            XCTAssertEqual(project.path, destination.path)
            XCTAssertEqual(draft.isDraft, true)
            XCTAssertEqual(model.workingDirectory, destination.path)
            XCTAssertFalse(model.gitMutationInProgress)
            let listed = try await model.ghqCatalog()
            XCTAssertEqual(listed?.repositories.map(\.relativePath), ["github.com/fixture/Sample-remote"])

            // ghq already has it: the same URL adds nothing new and opens the project again.
            try await model.openProject(.ghq(remote), request: request)
            XCTAssertEqual(model.projects.map(\.id), [projectID])
            XCTAssertTrue(model.terminate())
        }
        let sourceHead = try await git(["rev-parse", "HEAD"], in: source)
        let clonedHead = try await git(["rev-parse", "HEAD"], in: destination)
        XCTAssertEqual(clonedHead, sourceHead)

        let reopened = workspace(in: root)
        XCTAssertNil(reopened.startupFailure)
        reopened.start()
        defer { reopened.terminate() }
        XCTAssertEqual(reopened.projects.map(\.id), [projectID])
        XCTAssertEqual(reopened.conversation?.id, draftID)
        XCTAssertEqual(reopened.workingDirectory, destination.path)
    }

    func testRepositoryAlreadyInGhqIsAddedWithoutCloning() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // With no source, a clone would fail; the checkout ghq already lists is used instead.
        let ghq = try FakeGhq(in: root, source: root.appendingPathComponent("missing"))
        let existing = ghq.folder("bitbucket.org/team/service")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        _ = try await git(["init", "-q"], in: existing)
        let model = workspace(in: root, ghq: ghq)
        model.openFolder()
        let request = try XCTUnwrap(model.projectPicker)
        let catalog = try await model.ghqCatalog()
        let repository = try XCTUnwrap(catalog?.repositories.first)
        XCTAssertEqual(repository.relativePath, "bitbucket.org/team/service")
        XCTAssertEqual(repository.resolvedPath, existing.path)

        try await model.openProject(.ghq(XCTUnwrap(GhqRemote.parse("https://bitbucket.org/team/service.git"))),
                                    request: request)
        XCTAssertEqual(model.project?.path, existing.path)
        XCTAssertEqual(model.projects.count, 1)
    }

    func testFailedGhqGetShowsGitsMessageAndAddsNothing() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let ghq = try FakeGhq(in: root, source: root.appendingPathComponent("missing"))
        let model = workspace(in: root, ghq: ghq)
        model.openFolder()
        let request = try XCTUnwrap(model.projectPicker)
        do {
            try await model.openProject(.ghq(XCTUnwrap(GhqRemote.parse("https://github.com/fixture/gone"))), request: request)
            XCTFail("Registered a repository that could not be cloned")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("fatal:"), error.localizedDescription)
        }
        XCTAssertTrue(model.projects.isEmpty)
        XCTAssertFalse(model.gitMutationInProgress)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ghq.folder("github.com/fixture/gone").path))
    }

    func testWithoutGhqAddProjectSaysSoAndRelinkingNeverClones() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = try XCTUnwrap(GhqRemote.parse("https://github.com/fixture/any"))
        do {
            let missing = workspace(in: root)
            let catalog = try await missing.ghqCatalog()
            XCTAssertNil(catalog)
            missing.openFolder()
            do {
                try await missing.openProject(.ghq(remote), request: XCTUnwrap(missing.projectPicker))
                XCTFail("Cloned without ghq")
            } catch {
                XCTAssertEqual(error as? GhqClient.Failure, .notInstalled)
            }
            XCTAssertTrue(missing.terminate())
        }

        let folder = root.appendingPathComponent("Linked", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let source = try await makeCloneSource(in: root)
        let ghq = try FakeGhq(in: root, source: source)
        let model = workspace(in: root, ghq: ghq)
        try model.openProject(folder)
        model.openFolder(relinking: try XCTUnwrap(model.project?.id))
        do {
            try await model.openProject(.ghq(remote), request: XCTUnwrap(model.projectPicker))
            XCTFail("Relinked a project to a clone")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: ghq.folder("github.com/fixture/any").path))
        XCTAssertEqual(model.project?.path, folder.path)
    }

    func testStoppingAGhqCloneLetsGitCleanUpAndPreservesSelection() async throws {
        try await verifyGhqCloneStop(quitting: false)
    }

    func testQuittingStopsTheGhqCloneAndWaitsForIt() async throws {
        try await verifyGhqCloneStop(quitting: true)
    }

    private func verifyGhqCloneStop(quitting: Bool) async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appendingPathComponent("Current", isDirectory: true)
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: false)
        let ghq = try FakeGhq(in: root, source: nil, hang: true)
        let model = workspace(in: root, ghq: ghq)
        try model.openProject(current)
        let project = try XCTUnwrap(model.project)
        let draft = try XCTUnwrap(model.conversation)
        model.openFolder()
        let request = try XCTUnwrap(model.projectPicker)
        let target = ghq.folder("github.com/fixture/slow")

        let clone = Task {
            try await model.openProject(.ghq(XCTUnwrap(GhqRemote.parse("https://github.com/fixture/slow"))), request: request)
        }
        defer { clone.cancel() }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(10)
        while clock.now < deadline, !FileManager.default.fileExists(atPath: target.appendingPathComponent(".started").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path), "ghq get started")
        XCTAssertTrue(model.gitMutationInProgress)

        if quitting {
            let termination = try XCTUnwrap(model.cancelProjectCloneForQuit())
            if case .failure(let error) = await termination.result {
                XCTAssertTrue(error is CancellationError)
            } else {
                XCTFail("The clone finished before quit could stop it")
            }
        } else {
            clone.cancel()
        }
        do {
            try await clone.value
            XCTFail("A stopped clone was registered")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected cancellation, got \(error)")
        }
        // ghq and git get SIGTERM, so git removes the folder it was filling.
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(model.gitMutationInProgress)
        XCTAssertEqual(model.projects.map(\.id), [project.id])
        XCTAssertEqual(model.conversation?.id, draft.id)
    }

    func testFailedRegistrationLeavesTheGhqCloneToAddAgain() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try await makeCloneSource(in: root)
        let ghq = try FakeGhq(in: root, source: source)
        let remote = try XCTUnwrap(GhqRemote.parse("https://github.com/fixture/recover"))
        let destination = ghq.folder("github.com/fixture/recover")
        let model = workspace(in: root, ghq: ghq)
        model.openFolder()
        let request = try XCTUnwrap(model.projectPicker)
        let index = root.appendingPathComponent("workspace/workspace.json", isDirectory: true)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        do {
            try await model.openProject(.ghq(remote), request: request)
            XCTFail("Registered a clone when the workspace index could not be written")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(destination.path))
            XCTAssertTrue(error.localizedDescription.contains("Add project"))
        }
        XCTAssertTrue(model.projects.isEmpty)
        let cloned = try await git(["rev-parse", "HEAD"], in: destination)
        let original = try await git(["rev-parse", "HEAD"], in: source)
        XCTAssertEqual(cloned, original)

        try FileManager.default.removeItem(at: index)
        try await model.openProject(.ghq(remote), request: request)
        XCTAssertEqual(model.project?.path, destination.path)
        XCTAssertEqual(model.conversation?.isDraft, true)
    }

    private func makeCloneSource(in root: URL) async throws -> URL {
        let source = root.appendingPathComponent("Fixture Source.git", isDirectory: true)
        _ = try await git(["init", "-b", "fixture-default", "--template=", source.path], in: root)
        try Data("Disposable clone fixture\n".utf8).write(to: source.appendingPathComponent("README.md"))
        _ = try await git(["add", "--", "README.md"], in: source)
        _ = try await git(["-c", "user.name=Clone Fixture", "-c", "user.email=fixture@example.invalid",
                           "commit", "--no-gpg-sign", "-m", "Fixture content"], in: source)
        return source
    }

    private func git(_ arguments: [String], in folder: URL) async throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", folder.path] + arguments
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        process.environment = environment
        let result = try await WorkspaceCommand.capture(process, outputLimit: 4 * 1024)
        guard result.status == 0 else { throw WorkspaceError(result.errorMessage) }
        return String(decoding: result.output.bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root.resolvingSymlinksInPath()
    }

    /// Without `ghq`, the model finds no ghq, so a test never runs the user's.
    private func workspace(in root: URL, ghq: FakeGhq? = nil) -> WorkspaceModel {
        WorkspaceModel(root: root.appendingPathComponent("workspace", isDirectory: true),
                       keychainService: "dev.tncode.project-sources-test",
                       readCredential: { _ in nil },
                       makeProcess: { _, _ in throw WorkspaceError("The project fixture does not open Pi.") },
                       makeGhq: { ghq?.client })
    }
}

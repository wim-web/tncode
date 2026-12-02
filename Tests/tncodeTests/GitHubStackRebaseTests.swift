import Foundation
import XCTest
@testable import tncode

final class GitHubStackRebaseTests: XCTestCase {
    func testRebasesOnlyEachLayersOwnCommits() async throws {
        let fixture = try RebaseFixture()
        try fixture.makeBranches()
        let originalBottom = try fixture.oid("bottom")
        let originalTop = try fixture.oid("top")
        let operation = try fixture.operation()
        try await operation.run(remoteURL: { _ in fixture.directory.path })

        XCTAssertNotEqual(try fixture.oid("bottom"), originalBottom)
        XCTAssertNotEqual(try fixture.oid("top"), originalTop)
        XCTAssertEqual(try fixture.git(["rev-parse", "bottom^"]), try fixture.oid("main"))
        XCTAssertEqual(try fixture.git(["rev-parse", "top^"]), try fixture.oid("bottom"))
        XCTAssertEqual(try fixture.git(["show", "top:bottom.txt"]), "bottom")
        XCTAssertEqual(try fixture.git(["show", "top:top.txt"]), "top")
        XCTAssertEqual(try fixture.git(["show", "top:base.txt"]), "latest")
    }

    func testKeepsEarlierUpdateWhenALaterLayerConflicts() async throws {
        let fixture = try RebaseFixture()
        try fixture.makeBranches(conflict: true)
        let originalBottom = try fixture.oid("bottom")
        let originalTop = try fixture.oid("top")
        let operation = try fixture.operation()
        do {
            try await operation.run(remoteURL: { _ in fixture.directory.path })
            XCTFail("The top layer must conflict")
        } catch let error as GitHubStackError {
            XCTAssertEqual(error, .rebaseStopped(number: 2, updated: 1))
        }
        XCTAssertNotEqual(try fixture.oid("bottom"), originalBottom)
        XCTAssertEqual(try fixture.oid("top"), originalTop)
        XCTAssertEqual(try fixture.oid("main"), try fixture.git(["rev-parse", "bottom^"]))
    }

    func testRejectsChangedRemoteHeadsBeforePushingAnyLayer() async throws {
        let fixture = try RebaseFixture()
        try fixture.makeBranches()
        let operation = try fixture.operation()
        let originalBottom = try fixture.oid("bottom")
        try fixture.git(["branch", "-f", "top", "main"])
        let changedTop = try fixture.oid("top")
        do {
            try await operation.run(remoteURL: { _ in fixture.directory.path })
            XCTFail("The remote top branch no longer matches its expected head")
        } catch GitHubStackError.changed {}
        XCTAssertEqual(try fixture.oid("bottom"), originalBottom)
        XCTAssertEqual(try fixture.oid("top"), changedTop)
    }

    private final class RebaseFixture {
        let directory: URL

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("tncode-stack-remote-\(UUID())")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func makeBranches(conflict: Bool = false) throws {
            try git(["init", "--quiet", "--initial-branch=main"])
            try commit("base.txt", contents: "initial")
            try git(["checkout", "--quiet", "-b", "bottom"])
            try commit("bottom.txt", contents: "bottom")
            try git(["checkout", "--quiet", "-b", "top"])
            try commit(conflict ? "base.txt" : "top.txt", contents: "top")
            try git(["checkout", "--quiet", "main"])
            try commit("base.txt", contents: "latest")
        }

        func operation() throws -> GitHubStackRebase {
            let repository = try XCTUnwrap(GitHubRepository(owner: "fixture", name: "branches"))
            return GitHubStackRebase(
                base: .init(repository: repository, name: "main"),
                targets: [
                    .init(number: 1, repository: repository, branch: "bottom", head: try oid("bottom")),
                    .init(number: 2, repository: repository, branch: "top", head: try oid("top")),
                ],
                mergedHead: nil
            )
        }

        func oid(_ ref: String) throws -> String {
            try git(["rev-parse", ref])
        }

        private func commit(_ file: String, contents: String) throws {
            try contents.write(to: directory.appendingPathComponent(file), atomically: true, encoding: .utf8)
            try git(["add", file])
            try git(["commit", "--quiet", "-m", contents])
        }

        @discardableResult
        func git(_ arguments: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.currentDirectoryURL = directory
            process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.com"] + arguments
            process.environment = ["PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Failure() }
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private struct Failure: Error {}
    }
}

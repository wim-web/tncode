import Foundation
import XCTest
@testable import tncode

@MainActor
final class PullRequestGuideTests: XCTestCase {
    private let reference = GitHubPullRequestReference(url: "https://github.com/elsewhere/review/pull/42")!
    private let other = GitHubPullRequestReference(url: "https://github.com/elsewhere/other/pull/42")!
    private let reply = """
        {"stops":[
          {"title":"Transport changes","summary":"The service follows a new route.",
           "attention":{"kind":"contract","note":"Check the old callers."},
           "excerpts":[
             {"path":"Sources/Route.swift","side":"new","start":10,"end":11,"caption":"The new route"},
             {"path":"Sources/Route.swift","side":"old","start":11,"end":11,"caption":"The removed route"},
             {"path":"Sources/Route.swift","side":"new","start":11,"end":12,"caption":"Crosses hunks"},
             {"path":"Sources/Route.swift","side":"old","start":12,"end":12,"caption":"On the wrong side"},
             {"path":"../Credentials","side":"new","start":1,"end":1,"caption":"Outside the diff"}],
           "files":[{"path":"../Credentials","note":""}],
           "notes":[{"path":"Sources/Route.swift","line":11,"title":"Compatibility","body":"The new route retains old callers."},
                    {"path":"Sources/Route.swift","line":999,"title":"Bogus line","body":""}],
           "questions":["Why is this still compatible?"]},
          {"title":"Tests and fixtures","summary":"The binary fixture changed.","attention":null,"excerpts":[],
           "files":[{"path":"Tests/cases.bin","note":"See the fixture update."}],"notes":[],"questions":[]}
        ]}
        """

    func testExplicitWriteValidatesModelAnchorsAndPreservesGuideAfterFailedRewrite() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeGitHubFixture(in: root)
        let details = try makeDetails(for: reference)
        let folder = root.appendingPathComponent("workspace")
        let output = GuideWorker(reply: reply)
        let model = makeModel(folder: folder, worker: output)
        XCTAssertFalse(model.pullRequestGuideSettings.isEnabled)

        model.loadPullRequestGuide(for: reference)
        XCTAssertNil(model.pullRequestGuides[reference]?.guide)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.log.path))

        await model.writePullRequestGuide(reader: fixture.reader, details: details)
        XCTAssertEqual(output.commands.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.log.path))

        let writer = ModelSettings(provider: .openai, model: "fixture-writer")
        try model.savePullRequestGuideSettings(.init(isEnabled: true, model: writer, instructions: "Focus on compatibility."))
        await model.writePullRequestGuide(reader: fixture.reader, details: details)
        let guide = try XCTUnwrap(model.pullRequestGuides[reference]?.guide)
        let sent = try XCTUnwrap(output.commands.first)
        XCTAssertEqual(sent.config, writer)
        XCTAssertEqual(sent.instructions, "Focus on compatibility.")
        XCTAssertTrue(sent.context.contains(reference.url.absoluteString))
        XCTAssertTrue(sent.context.contains("+new route"))
        XCTAssertEqual(guide.reference, reference)
        XCTAssertEqual(guide.headOID, "head-one")
        XCTAssertEqual(guide.stops.count, 2)
        XCTAssertEqual(guide.stops[0].excerpts.map(\.anchor.side), [.new, .old])
        XCTAssertEqual(guide.stops[0].excerpts.map(\.lines), [["context", "new route"], ["old route"]])
        XCTAssertEqual(guide.stops[0].notes.map(\.line), [11])
        XCTAssertTrue(guide.stops[0].files.isEmpty)
        XCTAssertEqual(guide.stops[1].files.map(\.path), ["Tests/cases.bin"])
        XCTAssertTrue(guide.limitedContext, "The fixture has no patch.")
        XCTAssertTrue(guide.question("Why?", at: 0).contains(reference.url.absoluteString))
        XCTAssertTrue(guide.question("Why?", at: 0).contains("head-one"))

        model.setPullRequestGuidePosition(1, for: guide, finishing: true)
        let progressed = try XCTUnwrap(model.pullRequestGuides[reference]?.guide)
        XCTAssertEqual(progressed.position, 1)
        XCTAssertEqual(progressed.seen, [0, 1])

        output.reply = "{ malformed reply }"
        await model.writePullRequestGuide(reader: fixture.reader, details: details)
        if case .failed(let error, _)? = model.pullRequestGuides[reference]?.run {
            XCTAssertEqual(error as? PullRequestGuideError, .invalidResponse)
        } else {
            XCTFail("A malformed model response should be recoverable.")
        }
        XCTAssertEqual(model.pullRequestGuides[reference]?.guide, progressed)

        output.reply = reply
        output.beforeReply = { try Data("head-two".utf8).write(to: fixture.headFile) }
        await model.writePullRequestGuide(reader: fixture.reader, details: details)
        if case .failed(let error, _)? = model.pullRequestGuides[reference]?.run {
            XCTAssertEqual(error as? GitHubPullRequestFilesError, .revisionChanged)
        } else {
            XCTFail("A new head should invalidate the in-flight guide.")
        }
        XCTAssertEqual(model.pullRequestGuides[reference]?.guide, progressed)
        XCTAssertTrue(try String(contentsOf: fixture.log, encoding: .utf8).split(separator: "\n")
            .allSatisfy { $0.contains("repos/elsewhere/review/pulls/42") && $0.contains("--method GET") })

        let savedFiles = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let saved = try XCTUnwrap(savedFiles.first { $0.lastPathComponent.hasPrefix("review-guide-") })
        XCTAssertEqual(try JSONDecoder().decode(PullRequestGuide.self, from: Data(contentsOf: saved)), progressed)
        model.loadPullRequestGuide(for: other)
        XCTAssertNil(model.pullRequestGuides[other]?.guide)

        output.beforeReply = nil
        await model.writePullRequestGuide(reader: fixture.reader, details: try makeDetails(for: reference, head: "head-two"))
        let rewritten = try XCTUnwrap(model.pullRequestGuides[reference]?.guide)
        XCTAssertEqual(rewritten.headOID, "head-two")
        XCTAssertEqual(rewritten.position, 0)
        XCTAssertTrue(rewritten.seen.isEmpty)
    }

    func testPartialHunksAndUnknownFilesCannotBecomeGuideAnchors() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeGitHubFixture(in: root)
        let details = try makeDetails(for: reference)
        let (input, _) = try await PullRequestGuideInput.load(reader: fixture.reader, details: details)
        let answer = """
            {"stops":[{"title":"Missing lines","summary":"Only invented anchors","attention":null,
             "excerpts":[{"path":"Sources/Route.swift","side":"new","start":30,"end":30,"caption":""}],
             "files":[{"path":"Another.swift","note":""}],"notes":[],"questions":[]}]}
            """
        XCTAssertThrowsError(try input.guide(from: answer, model: ModelSettings(), date: Date())) {
            XCTAssertEqual($0 as? PullRequestGuideError, .invalidResponse)
        }
    }

    private func makeDetails(for reference: GitHubPullRequestReference, head: String = "head-one") throws -> GitHubPullRequestDetails {
        let pullRequest = try JSONDecoder().decode(GitHubPullRequest.self, from: Data("""
            {"number":42,"title":"Route transport","state":"OPEN","isDraft":false,"author":null}
            """.utf8))
        return GitHubPullRequestDetails(pullRequest: pullRequest, reference: reference, headRef: "topic",
                                        headOID: head, baseRef: "main", body: "Fixture description.", checks: [])
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tncode-guide-test-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func makeModel(folder: URL, worker: GuideWorker) -> WorkspaceModel {
        WorkspaceModel(root: folder, keychainService: "unused-\(UUID())", piAgentDirectory: folder,
                       credentialExists: { _ in true }, readCredential: { _ in "synthetic-api-key" },
                       makeProcess: { _, _ in worker }, makeAgentProcess: { _, _ in worker })
    }

    private func makeGitHubFixture(in root: URL) throws -> (reader: GitHubReader, log: URL, headFile: URL) {
        let log = root.appendingPathComponent("gh.log")
        let head = root.appendingPathComponent("head")
        try Data("head-one".utf8).write(to: head)
        let executable = root.appendingPathComponent("gh")
        let script = #"""
            #!/bin/sh
            printf '%s %s %s %s %s %s\n' "$1" "$2" "$3" "$4" "$5" "$6" >> "$GUIDE_LOG"
            case "$2" in
                repos/elsewhere/review/pulls/42)
                    printf '{"number":42,"html_url":"https://github.com/elsewhere/review/pull/42","head":{"sha":"%s"},"base":{"sha":"base-one"},"changed_files":2}\n' "$(/bin/cat "$GUIDE_HEAD")"
                    ;;
                repos/elsewhere/review/pulls/42/files*)
                    /bin/cat <<'JSON'
            [{"filename":"Sources/Route.swift","status":"modified","additions":3,"deletions":1,"patch_too_large":false,
              "patch":"@@ -10,2 +10,2 @@\n context\n-old route\n+new route\n@@ -12,0 +12 @@\n+separate hunk\n@@ -30,0 +30,2 @@\n+truncated"},
             {"filename":"Tests/cases.bin","status":"modified","additions":0,"deletions":0,"patch_too_large":false}]
            JSON
                    ;;
                *) exit 44 ;;
            esac
            """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return (GitHubReader(directory: root.path, environment: ["PATH": root.path, "GUIDE_LOG": log.path, "GUIDE_HEAD": head.path]), log, head)
    }

    private final class GuideWorker: PiConnection {
        var onEvent: ((PiEvent) -> Void)?
        var onClose: (() -> Void)?
        var commands: [GeneratePullRequestGuide] = []
        var reply: String
        var beforeReply: (() throws -> Void)?

        init(reply: String) { self.reply = reply }

        func send(_ command: any Encodable) throws {
            let generate = try XCTUnwrap(command as? GeneratePullRequestGuide)
            commands.append(generate)
            try beforeReply?()
            onEvent?(.reviewGuide(reply))
        }

        func close() {}
    }
}

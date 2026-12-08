import XCTest
@testable import tncode

@MainActor
final class PiProcessTests: XCTestCase {
    func testSendingToAHelperThatExitedThrowsWithoutEndingThisProcess() async throws {
        let worker = try PiProcess(config: nil, cwd: NSTemporaryDirectory(), executable: URL(fileURLWithPath: "/usr/bin/true"),
                                   arguments: [])
        defer { worker.close() }
        let closed = expectation(description: "Helper exited")
        worker.onClose = { closed.fulfill() }
        await fulfillment(of: [closed], timeout: 5)
        // Nothing reads the pipe now. Without F_SETNOSIGPIPE, this write ends the process with SIGPIPE.
        XCTAssertThrowsError(try worker.send(["type": "abort"]))
    }

    func testDeliversCompleteEventsInOrderAcrossPipeReads() async throws {
        let directory = FileManager.default.temporaryDirectory
        let output = directory.appendingPathComponent(UUID().uuidString)
        let longText = String(repeating: "line\n添付画像", count: 8_192)
        let partial = try JSONEncoder().encode(["type": "partial", "text": longText])
        let lines = [
            #"{"type":"activity","text":"before"}"#,
            "",
            "{invalid}",
            String(decoding: partial, as: UTF8.self),
            #"{"type":"activity","text":"after"}"#,
            #"{"type":"activity","text":"missing newline"}"#
        ]
        try Data(lines.joined(separator: "\r\n").utf8).write(to: output)
        defer { try? FileManager.default.removeItem(at: output) }

        let worker = try PiProcess(config: nil, cwd: directory.path, executable: URL(fileURLWithPath: "/bin/cat"),
                                   arguments: [output.path])
        defer { worker.close() }
        let closed = expectation(description: "End of worker output")
        var events: [String] = []
        worker.onEvent = { event in
            switch event {
            case let .activity(text): events.append(text)
            case let .partial(text):
                XCTAssertEqual(text, longText)
                events.append("partial")
            default: XCTFail("Unexpected worker event")
            }
        }
        worker.onClose = {
            events.append("closed")
            closed.fulfill()
        }
        await fulfillment(of: [closed], timeout: 5)
        XCTAssertEqual(events, ["before", "partial", "after", "closed"])
    }
}

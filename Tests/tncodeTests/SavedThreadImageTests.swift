import UniformTypeIdentifiers
import XCTest
@testable import tncode

final class SavedThreadImageTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let projectID = UUID()
    private let threadID = UUID()
    private var folder: URL {
        WorkspaceStore.historyComponents(project: projectID, conversation: threadID).reduce(root) { $0.appendingPathComponent($1) }
    }
    private let attachment = UUID()
    private let other = UUID()

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    func testNativeHistoryReturnsOnlyTheRequestedUserImage() throws {
        let png = try makeAttachmentImage(width: 2, height: 3, type: .png)
        let photo = ["id": attachment.uuidString.lowercased(), "name": "sent.png",
                     "mimeType": "image/png", "imageData": png.base64EncodedString()]
        let text = ["id": other.uuidString, "name": "notes.txt", "mimeType": "text/plain", "textData": "aGk="]
        try write([
            ["id": "reply", "role": "assistant", "text": "Review", "attachments": [photo]],
            ["id": "asked", "role": "user", "text": "Review these", "attachments": [text, photo]],
            ["id": "damaged", "role": "user", "text": "Look", "attachments": [
                ["id": attachment.uuidString, "name": "shot.png", "mimeType": "image/png", "imageData": "aGk="]
            ]]
        ], to: WorkspaceHistory.agentMessagesFile)

        XCTAssertEqual(read("asked", attachment), .init(mimeType: "image/png", data: png))
        XCTAssertNil(read("asked", other))
        XCTAssertNil(read("reply", attachment))
        XCTAssertNil(read("damaged", attachment))
        XCTAssertNil(read("missing", attachment))
    }

    func testPiPairsImagesInOrderAndRejectsAnIncompleteSet() throws {
        let png = try makeAttachmentImage(width: 2, height: 3, type: .png)
        let jpeg = try makeAttachmentImage(width: 4, height: 1, type: .jpeg)
        let metadata = [["id": other.uuidString, "name": "first.png", "mimeType": "image/png"],
                        ["id": UUID().uuidString, "name": "note.txt", "mimeType": "text/plain", "textData": "aGk="],
                        ["id": attachment.uuidString, "name": "second.png", "mimeType": "image/png"]]
        let content = [["type": "text", "text": "Compare"],
                       ["type": "image", "mimeType": "image/png", "data": png.base64EncodedString()],
                       ["type": "image", "mimeType": "image/jpeg", "data": jpeg.base64EncodedString()]]
        func entry(id: String, blocks: [[String: String]]) -> [String: Any] {
            ["type": "message", "id": id, "message": ["role": "user", "content": blocks,
                                                      "workspaceInput": ["text": "Compare", "attachments": metadata]]]
        }
        try write([["type": "session", "version": 3, "id": threadID.uuidString],
                   entry(id: "8adc28bf", blocks: content), entry(id: "8adc28c0", blocks: Array(content.dropLast()))],
                  to: "session.jsonl")
        XCTAssertEqual(read("8adc28bf", attachment), .init(mimeType: "image/jpeg", data: jpeg))
        XCTAssertEqual(read("8adc28bf", other), .init(mimeType: "image/png", data: png))
        XCTAssertNil(read("8adc28c0", other))
    }

    func testPiHandoffFindsAnAgentImageByTheOriginalMessageID() throws {
        let png = try makeAttachmentImage(width: 1, height: 1, type: .png)
        let record: [String: Any] = ["id": "origin", "role": "user", "text": "Look", "attachments": [
            ["id": attachment.uuidString, "name": "shot.png", "mimeType": "image/png", "imageData": png.base64EncodedString()]
        ]]
        try write([["type": "session", "version": 3, "id": threadID.uuidString],
                   ["type": "custom", "id": "handoff", "customType": "tncode.agentHistory", "data": ["records": [record]]]],
                  to: "handoff.jsonl")
        XCTAssertEqual(read("origin", attachment), .init(mimeType: "image/png", data: png))
        XCTAssertNil(read("handoff", attachment))
    }

    func testUnrelatedSessionAndSymlinkedHistoryCannotSupplyAnImage() throws {
        let png = try makeAttachmentImage(width: 2, height: 3, type: .png)
        let photo = ["id": attachment.uuidString, "mimeType": "image/png", "imageData": png.base64EncodedString()]
        let record: [String: Any] = ["id": "ask", "role": "user", "text": "Look", "attachments": [photo]]
        try write([record], to: "other.ndjson")
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(WorkspaceHistory.agentMessagesFile),
                                                   withDestinationURL: folder.appendingPathComponent("other.ndjson"))
        try write([["type": "session", "version": 3, "id": UUID().uuidString],
                   ["type": "custom", "customType": "tncode.agentHistory", "data": ["records": [record]]]],
                  to: "session.jsonl")
        XCTAssertNil(read("ask", attachment))
    }

    private func read(_ id: String, _ attachmentID: UUID) -> ComposerAttachment.Payload? {
        SavedThreadImage.read(in: root, projectID: projectID, threadID: threadID, messageID: id, attachmentID: attachmentID)
    }

    private func write(_ records: [[String: Any]], to name: String) throws {
        var data = Data()
        for record in records {
            data += try JSONSerialization.data(withJSONObject: record)
            data.append(0x0a)
        }
        try data.write(to: folder.appendingPathComponent(name))
    }
}

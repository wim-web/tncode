import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum SavedThreadImage {
    private typealias Record = [String: Any]
    private static let maxSavedImageBytes = 4 * 1024 * 1024

    static func read(in root: URL, projectID: UUID, threadID: UUID, messageID: String,
                     attachmentID: UUID) -> ComposerAttachment.Payload? {
        let directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        let marker = Data("\"\(messageID)\"".utf8)
        for name in [WorkspaceHistory.agentMessagesFile, nil] {
            guard !Task.isCancelled,
                  let file = try? WorkspaceHistory.open(in: directory, projectID: projectID, threadID: threadID,
                                                        named: name) else { continue }
            defer { try? file.close() }
            var needsHeader = name == nil
            do {
                try WorkspaceHistory.readLines(in: file) { line in
                    if needsHeader {
                        guard let header = (try? JSONSerialization.jsonObject(with: line)) as? Record,
                              header["type"] as? String == "session", header["id"] as? String == threadID.uuidString,
                              let version = header["version"] as? Int, version >= 2 else { throw Scan.invalidSession }
                        needsHeader = false
                        return
                    }
                    guard line.range(of: marker) != nil else { return }
                    try autoreleasepool {
                        guard let record = (try? JSONSerialization.jsonObject(with: line)) as? Record else { return }
                        let image = name == nil ? piImage(record, messageID, attachmentID)
                            : nativeImage(record, messageID, attachmentID)
                        if let image { throw Scan.found(image) }
                    }
                }
            } catch Scan.found(let image) {
                return image
            } catch {
                return nil
            }
        }
        return nil
    }

    private enum Scan: Error {
        case found(ComposerAttachment.Payload)
        case invalidSession
    }

    private static func nativeImage(_ record: Record, _ messageID: String, _ attachmentID: UUID) -> ComposerAttachment.Payload? {
        guard record["id"] as? String == messageID, record["role"] as? String == "user", record["text"] is String,
              let attachments = record["attachments"] as? [Record],
              let attachment = attachments.first(where: { uuid($0) == attachmentID }) else { return nil }
        return payload(mimeType: attachment["mimeType"], encoded: attachment["imageData"])
    }

    private static func piImage(_ entry: Record, _ messageID: String, _ attachmentID: UUID) -> ComposerAttachment.Payload? {
        if entry["type"] as? String == "custom", entry["customType"] as? String == "tncode.agentHistory",
           let data = entry["data"] as? Record, let held = data["records"] as? [Record] {
            for record in held {
                if let image = nativeImage(record, messageID, attachmentID) { return image }
            }
            return nil
        }
        guard entry["type"] as? String == "message", entry["id"] as? String == messageID,
              let message = entry["message"] as? Record, message["role"] as? String == "user",
              let input = message["workspaceInput"] as? Record, let attachments = input["attachments"] as? [Record],
              let content = message["content"] as? [Record] else { return nil }
        let submissionOrder = attachments.filter { imageType($0["mimeType"]) != nil }
        let images = content.filter { $0["type"] as? String == "image" }
        guard submissionOrder.count == images.count,
              let index = submissionOrder.firstIndex(where: { uuid($0) == attachmentID }) else { return nil }
        return payload(mimeType: images[index]["mimeType"], encoded: images[index]["data"])
    }

    private static func uuid(_ attachment: Record) -> UUID? {
        (attachment["id"] as? String).flatMap(UUID.init(uuidString:))
    }

    private static func imageType(_ mimeType: Any?) -> UTType? {
        switch mimeType as? String {
        case "image/png": .png
        case "image/jpeg": .jpeg
        default: nil
        }
    }

    private static func payload(mimeType: Any?, encoded: Any?) -> ComposerAttachment.Payload? {
        guard let mimeType = mimeType as? String, let type = imageType(mimeType),
              let encoded = encoded as? String, encoded.utf8.count <= (maxSavedImageBytes + 2) / 3 * 4,
              let bytes = Data(base64Encoded: encoded), !bytes.isEmpty, bytes.count <= maxSavedImageBytes,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == type.identifier,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return ComposerAttachment.Payload(mimeType: mimeType, data: bytes)
    }
}

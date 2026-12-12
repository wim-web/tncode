import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct RemoteImageRequest: Decodable, Equatable, Sendable {
    enum Size: String, Decodable, Sendable {
        case thumb, full

        var maximumEdge: Int { self == .thumb ? 480 : 4096 }
    }

    enum Source: Equatable, Sendable {
        case path(String)
        case attachment(UUID)
    }

    let id: UUID
    let device: String
    let threadID: UUID
    let messageID: String
    let size: Size
    let source: Source

    private enum Field: String, CodingKey { case id, device, threadID, messageID, size, path, attachmentID }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        id = try fields.decode(UUID.self, forKey: .id)
        device = try fields.decode(String.self, forKey: .device)
        threadID = try fields.decode(UUID.self, forKey: .threadID)
        messageID = try fields.decode(String.self, forKey: .messageID)
        size = try fields.decode(Size.self, forKey: .size)
        guard fields.contains(.path) != fields.contains(.attachmentID) else {
            throw DecodingError.dataCorruptedError(forKey: .path, in: fields, debugDescription: "Expected one image source.")
        }
        if fields.contains(.path) {
            source = .path(try fields.decode(String.self, forKey: .path))
        } else {
            source = .attachment(try fields.decode(UUID.self, forKey: .attachmentID))
        }
    }

    var stagedName: String { "image-\(id.uuidString.lowercased()).png" }
}

enum RemoteImageSource: Equatable, Sendable {
    case workspace(directory: String, path: String, markdown: String)
    case attachment(root: URL, projectID: UUID, threadID: UUID, messageID: String, attachmentID: UUID)

    func bitmap(maximumEdge: Int) throws -> CGImage {
        switch self {
        case .workspace(let directory, let path, let markdown):
            let referenced = ChatMarkdownBlock.imageReferences(in: markdown, includingLocalLinks: true).contains {
                guard case .workspace(let value)? = $0.source else { return false }
                return value.utf8.elementsEqual(path.utf8)
            }
            guard referenced else { throw WorkspaceMediaError.image }
            return try WorkspaceFiles(directory: directory).imageBitmap(at: path, maximumEdge: maximumEdge)
        case .attachment(let root, let projectID, let threadID, let messageID, let attachmentID):
            guard let payload = SavedThreadImage.read(in: root, projectID: projectID, threadID: threadID,
                                                      messageID: messageID, attachmentID: attachmentID) else {
                throw WorkspaceMediaError.image
            }
            return try WorkspaceMediaFormat.image.imageBitmap(payload.data, maximumEdge: maximumEdge)
        }
    }
}

actor RemoteImageLoader {
    func writeReservedFile(_ source: RemoteImageSource, for request: RemoteImageRequest, in folder: URL) -> Bool {
        let path = folder.appendingPathComponent(request.stagedName).path
        let descriptor = Darwin.open(path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size == 0,
              let data = try? png(source, maximumEdge: request.size.maximumEdge) else { return false }
        do {
            try file.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    private func png(_ source: RemoteImageSource, maximumEdge: Int) throws -> Data {
        let image = try source.bitmap(maximumEdge: maximumEdge)
        let scale = min(1, Double(maximumEdge) / Double(max(image.width, image.height)))
        let width = max(1, Int(Double(image.width) * scale))
        let height = max(1, Int(Double(image.height) * scale))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw WorkspaceMediaError.image
        }
        canvas.interpolationQuality = .high
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let png = NSMutableData()
        guard let bitmap = canvas.makeImage(),
              let output = CGImageDestinationCreateWithData(png, UTType.png.identifier as CFString, 1, nil) else {
            throw WorkspaceMediaError.image
        }
        CGImageDestinationAddImage(output, bitmap, nil)
        guard CGImageDestinationFinalize(output) else { throw WorkspaceMediaError.image }
        return png as Data
    }
}

import Foundation

struct RemotePreviewRequest: Decodable, Equatable, Sendable {
    private enum Kind: String, Decodable { case widget, visualization }

    enum Selection: Equatable, Sendable {
        case widget
        case visualization(line: Int)
    }

    let id: UUID
    let device: String
    let threadID: UUID
    let messageID: String
    let selection: Selection

    private enum Field: String, CodingKey { case id, device, threadID, messageID, kind, line }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        id = try fields.decode(UUID.self, forKey: .id)
        device = try fields.decode(String.self, forKey: .device)
        threadID = try fields.decode(UUID.self, forKey: .threadID)
        messageID = try fields.decode(String.self, forKey: .messageID)
        switch try fields.decode(Kind.self, forKey: .kind) {
        case .widget:
            guard !fields.contains(.line) else {
                throw DecodingError.dataCorruptedError(forKey: .line, in: fields, debugDescription: "A widget has no line.")
            }
            selection = .widget
        case .visualization:
            let line = try fields.decode(Int.self, forKey: .line)
            guard line >= 0 else {
                throw DecodingError.dataCorruptedError(forKey: .line, in: fields, debugDescription: "Expected a nonnegative line.")
            }
            selection = .visualization(line: line)
        }
    }

    var stagedName: String { "preview-\(id.uuidString.lowercased()).html" }
}

enum RemotePreviewSource: Equatable, Sendable {
    case widget(history: URL, widget: ChatWidget)
    case visualization(directory: String, markdown: String, line: Int)

    func html() throws -> String {
        switch self {
        case .widget(let history, let widget):
            return try widget.html(in: history)
        case .visualization(let directory, let markdown, let line):
            guard let reference = ChatVisualization.references(in: markdown).first(where: { $0.line == line })?.reference else {
                throw WorkspaceFileError.unsupportedPath
            }
            return try reference.html(in: directory)
        }
    }
}

actor RemotePreviewLoader {
    func writeReservedFile(_ source: RemotePreviewSource, for request: RemotePreviewRequest, in folder: URL) -> Bool {
        RemoteStagedFile.write(in: folder, name: request.stagedName) {
            let html = try source.html()
            guard !html.isEmpty else { throw WorkspaceFileError.unsupportedPath }
            return Data(html.utf8)
        }
    }
}

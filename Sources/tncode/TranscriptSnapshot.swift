import Darwin
import Foundation

/// The messages a thread last showed, kept in its history folder so that opening the thread shows them while its
/// worker starts. The worker's history stays the truth and replaces them when it arrives.
struct TranscriptSnapshot: Codable {
    /// Not `.jsonl`, `messages.ndjson`, `agent-thread.json` or `codex-thread.json`, the only names Pi's session scan,
    /// the Sidecar and `WorkspaceHistory` read in a history folder.
    static let fileName = "transcript-snapshot.json"

    let threadID: UUID
    let messages: [ChatMessage]

    /// The snapshot saved for `threadID` in its history folder, or nil when there is none or it can't be read.
    static func load(threadID: UUID, from folder: URL) -> [ChatMessage]? {
        guard let file = openFile(in: folder) else { return nil }
        return read(threadID: threadID, file: file)
    }

    /// An idle panel retains the messages it last read. Read the snapshot again when that file changes.
    static func loadIfChanged(threadID: UUID, from folder: URL, since previous: inout FileContentRevision?) -> [ChatMessage]? {
        guard let file = openFile(in: folder) else {
            previous = nil
            return nil
        }
        let before = revision(of: file)
        if let before, before == previous { return nil }
        let messages = read(threadID: threadID, file: file)
        previous = messages != nil && before == revision(of: file) ? before : nil
        return messages
    }

    private static func revision(of file: FileHandle) -> FileContentRevision? {
        var metadata = stat()
        return fstat(file.fileDescriptor, &metadata) == 0 ? FileContentRevision(metadata) : nil
    }

    private static func openFile(in folder: URL) -> FileHandle? {
        let fd = Darwin.open(folder.appendingPathComponent(fileName).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func read(threadID: UUID, file: FileHandle) -> [ChatMessage]? {
        guard let data = try? file.readToEnd(), let snapshot = try? JSONDecoder().decode(Self.self, from: data),
              snapshot.threadID == threadID, !snapshot.messages.isEmpty else { return nil }
        return snapshot.messages
    }

    /// Replaces the snapshot in the thread's history folder, readable only by the user. An empty transcript removes
    /// it, and a missing folder stays missing: the worker creates the folder before it reports any history.
    static func save(_ messages: [ChatMessage], threadID: UUID, in folder: URL) {
        let file = folder.appendingPathComponent(fileName)
        guard !messages.isEmpty else {
            unlink(file.path)
            return
        }
        guard let data = try? JSONEncoder().encode(Self(threadID: threadID, messages: messages)) else { return }
        let temporary = folder.appendingPathComponent(".\(fileName)-\(UUID().uuidString)")
        let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(temporary.path, file.path) == 0 else { throw POSIXError(.EIO) }
        } catch {
            unlink(temporary.path)
        }
    }
}

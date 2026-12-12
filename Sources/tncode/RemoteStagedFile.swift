import Darwin
import Foundation

enum RemoteStagedFile {
    static func write(in folder: URL, name: String, contents: () throws -> Data) -> Bool {
        let path = folder.appendingPathComponent(name).path
        let descriptor = Darwin.open(path, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size == 0,
              let data = try? contents() else { return false }
        do {
            try file.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }
}

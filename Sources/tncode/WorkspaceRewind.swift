import Darwin
import Foundation

struct WorkspaceRewind: Codable {
    struct Target: Codable {
        let project: UUID
        let thread: UUID
        let request: UUID

        var stage: String { ".rewind-\(request.uuidString)" }
        var backup: String { ".rewind-backup-\(request.uuidString)" }

        func withHistory<T>(in root: URL, _ work: (Int32) throws -> T) throws -> T {
            try withDirectory(root.resolvingSymlinksInPath().path, in: AT_FDCWD) { rootFD in
                let components = WorkspaceStore.historyComponents(project: project, conversation: thread)
                return try withDirectory(components[0], in: rootFD) { sessions in
                    try withDirectory(components[1], in: sessions) { project in
                        try withDirectory(components[2], in: project, work)
                    }
                }
            }
        }

        func discardStage(in history: Int32) throws {
            try removeDirectory(stage, in: history)
        }
    }

    let target: Target
    let original: [String]
    let replacement: [String]

    init(target: Target, history: Int32) throws {
        self.target = target
        original = try names(in: history).filter(Self.isHistoryFile).sorted()
        replacement = try withDirectory(target.stage, in: history) { try names(in: $0).sorted() }
        try validate()
        for name in original { try requireFile(name, in: history) }
        try withDirectory(target.stage, in: history) { stage in
            for name in replacement { try requireFile(name, in: stage) }
        }
    }

    private func validate() throws {
        let files = Set(replacement)
        guard original.allSatisfy(Self.isHistoryFile), Set(original).count == original.count,
              files.count == replacement.count,
              files.isEmpty || files == [target.thread.uuidString + ".jsonl"] ||
              files == [WorkspaceHistory.agentMessagesFile, WorkspaceHistory.agentThreadFile] else {
            throw POSIXError(.EINVAL)
        }
    }

    private static func isHistoryFile(_ name: String) -> Bool {
        guard !name.contains("/"), !name.utf8.contains(0) else { return false }
        return name.hasSuffix(".jsonl") || name == WorkspaceHistory.agentMessagesFile ||
            name == WorkspaceHistory.agentThreadFile || name == "codex-thread.json" || name == TranscriptSnapshot.fileName
    }

    func writeJournal(in history: Int32, _ write: () throws -> Void) throws {
        guard mkdirat(history, target.backup, 0o700) == 0 else { throw WorkspaceHistory.accessError(errno) }
        do {
            try write()
        } catch {
            _ = unlinkat(history, target.backup, AT_REMOVEDIR)
            throw error
        }
    }

    func install(in history: Int32) throws {
        try withDirectory(target.backup, in: history) { backup in
            for name in original { try moveFile(name, from: history, to: backup) }
        }
        try withDirectory(target.stage, in: history) { stage in
            for name in replacement { try moveFile(name, from: stage, to: history) }
        }
    }

    func recover(in root: URL, committed: Bool) throws {
        try validate()
        try target.withHistory(in: root) { history in
            if !committed { try restore(in: history) }
            try target.discardStage(in: history)
            try removeDirectory(target.backup, in: history)
        }
    }

    private func restore(in history: Int32) throws {
        // Original names lacking a backup were either never moved or have already been restored.
        let old = Set(original)
        let active = Set(try names(in: history))
        for name in replacement where !old.contains(name) && active.contains(name) {
            try removeFile(name, in: history)
        }
        try withDirectoryIfPresent(target.backup, in: history) { backup in
            for name in try names(in: backup) {
                guard old.contains(name) else { throw POSIXError(.EINVAL) }
                try requireFile(name, in: backup)
                guard renameat(backup, name, history, name) == 0 else { throw WorkspaceHistory.accessError(errno) }
            }
        }
        for name in original { try requireFile(name, in: history) }
    }
}

private func withDirectory<T>(_ name: String, in parent: Int32, _ work: (Int32) throws -> T) throws -> T {
    guard let result = try withDirectoryIfPresent(name, in: parent, work) else { throw POSIXError(.ENOENT) }
    return result
}

private func withDirectoryIfPresent<T>(_ name: String, in parent: Int32, _ work: (Int32) throws -> T) throws -> T? {
    let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    if directory < 0 && errno == ENOENT { return nil }
    guard directory >= 0 else { throw WorkspaceHistory.accessError(errno) }
    defer { close(directory) }
    return try work(directory)
}

private func names(in directory: Int32) throws -> [String] {
    let copy = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard copy >= 0 else { throw WorkspaceHistory.accessError(errno) }
    guard let stream = fdopendir(copy) else {
        let code = errno
        close(copy)
        throw WorkspaceHistory.accessError(code)
    }
    defer { closedir(stream) }
    var result: [String] = []
    while true {
        errno = 0
        guard let entry = readdir(stream) else {
            if errno != 0 { throw WorkspaceHistory.accessError(errno) }
            return result
        }
        let capacity = Int(entry.pointee.d_namlen) + 1
        guard let name = withUnsafePointer(to: &entry.pointee.d_name, {
            $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingUTF8: $0) }
        }) else { throw POSIXError(.EINVAL) }
        if name != "." && name != ".." { result.append(name) }
    }
}

private func requireFile(_ name: String, in directory: Int32) throws {
    var metadata = stat()
    guard fstatat(directory, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else { throw WorkspaceHistory.accessError(errno) }
    guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1 else { throw POSIXError(.EINVAL) }
}

private func moveFile(_ name: String, from source: Int32, to destination: Int32) throws {
    try requireFile(name, in: source)
    guard renameatx_np(source, name, destination, name, UInt32(RENAME_EXCL)) == 0 else {
        throw WorkspaceHistory.accessError(errno)
    }
}

private func removeFile(_ name: String, in directory: Int32) throws {
    if unlinkat(directory, name, 0) != 0 && errno != ENOENT { throw WorkspaceHistory.accessError(errno) }
}

private func removeDirectory(_ name: String, in parent: Int32) throws {
    try withDirectoryIfPresent(name, in: parent) { directory in
        for file in try names(in: directory) { try removeFile(file, in: directory) }
    }
    if unlinkat(parent, name, AT_REMOVEDIR) != 0 && errno != ENOENT { throw WorkspaceHistory.accessError(errno) }
}

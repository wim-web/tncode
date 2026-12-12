import CoreGraphics
import Darwin
import Foundation

struct WorkspaceFilesLocation: Hashable, Sendable {
    let threadID: UUID
    let directory: String

    init?(thread: Conversation, project: Project) {
        guard !thread.workingLocation.needsWorktree else { return nil }
        threadID = thread.id
        directory = thread.workingLocation.directory(in: project)
    }
}

struct WorkspaceFileTarget: Hashable, Sendable {
    let location: WorkspaceFilesLocation
    let path: String

    var fullPath: String { URL(fileURLWithPath: location.directory).appendingPathComponent(path).path }

    func composerMention() throws -> String {
        try WorkspaceFiles(directory: location.directory).validateMentionPath(path)
        return WorkspaceFileMention.serialize(path)
    }
}

enum WorkspaceFileError: LocalizedError, Equatable {
    case missing
    case unsupportedPath
    case readOnly
    case changed
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .missing: String(localized: "The file or folder is missing.")
        case .unsupportedPath: String(localized: "This path cannot be opened from the workspace.")
        case .readOnly: String(localized: "This file is read-only.")
        case .changed: String(localized: "The file changed on disk. Copy your edits or discard them to reload the file.")
        case .tooLarge: String(localized: "This edit exceeds the 1 MiB save limit.")
        }
    }
}

struct WorkspaceFileEntry: Identifiable, Sendable {
    let path: String
    let kind: Kind
    /// Descendants immediately follow their folder in the depth-first file index.
    fileprivate(set) var descendantCount = 0

    enum Kind: Sendable { case folder, file, link }

    var id: String { path }
    var name: String { String(path.split(separator: "/").last ?? "") }
}

struct WorkspaceFileTree: Sendable {
    let entries: [WorkspaceFileEntry]
    let truncated: Bool
    let folderPaths: [String]
    private let folderContents: [String: [Range<Int>]]

    fileprivate init(entries: [WorkspaceFileEntry], truncated: Bool) {
        self.entries = entries
        self.truncated = truncated
        var paths: [String] = []
        var contents = ["": [entries.indices]]
        for (index, entry) in entries.enumerated() where entry.kind == .folder {
            paths.append(entry.path)
            let start = index + 1
            contents[entry.path, default: []].append(start..<(start + entry.descendantCount))
        }
        folderPaths = paths
        folderContents = contents
    }

    func matching(_ query: String) -> [WorkspaceFileEntry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? [] : entries.filter { $0.path.localizedStandardContains(term) }
    }

    /// The rows the explorer shows. A search keeps the tree's shape: it shows the matches and the folders above them.
    func rows(expanded: Set<String>, query: String) -> [WorkspaceFileTreeRow] {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var rows: [WorkspaceFileTreeRow] = []
            var index = entries.startIndex
            while index < entries.endIndex {
                let entry = entries[index]
                let open = entry.kind == .folder && expanded.contains(entry.path)
                rows.append(WorkspaceFileTreeRow(entry: entry, isExpanded: open))
                index += 1 + (open ? 0 : entry.descendantCount)
            }
            return rows
        }
        var visible = Set<String>()
        var opened = Set<String>()
        for match in matching(query) {
            visible.insert(match.path)
            for folder in WorkspaceFilePath.ancestors(of: match.path) {
                visible.insert(folder)
                opened.insert(folder)
            }
        }
        return entries.filter { visible.contains($0.path) }
            .map { WorkspaceFileTreeRow(entry: $0, isExpanded: opened.contains($0.path)) }
    }

    /// A folder's direct children, folders first; "" is the workspace folder.
    func children(of folder: String) -> [WorkspaceFileEntry] {
        var children: [WorkspaceFileEntry] = []
        for range in folderContents[folder] ?? [] {
            var index = range.lowerBound
            while index < range.upperBound {
                let entry = entries[index]
                if entry.kind != .link { children.append(entry) }
                index += 1 + entry.descendantCount
            }
        }
        return children
    }

    func containsFolder(_ path: String) -> Bool {
        folderContents[path] != nil
    }
}

struct WorkspaceFileTreeRow: Identifiable, Sendable {
    let entry: WorkspaceFileEntry
    let isExpanded: Bool

    var id: String { entry.path }
    var depth: Int { entry.path.reduce(0) { $1 == "/" ? $0 + 1 : $0 } }
}

enum WorkspaceFilePath {
    /// The folders that contain a path, outermost first.
    static func ancestors(of path: String) -> [String] {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.indices.dropLast().map { parts[...$0].joined(separator: "/") }
    }

    static func parent(of path: String) -> String? {
        guard !path.isEmpty else { return nil }
        return path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }
}

/// One crumb of the Files path bar: the project, then each folder, then the open file.
struct WorkspaceFileBreadcrumb: Equatable, Sendable {
    enum Kind: Sendable { case project, folder, file }

    let label: String
    let path: String
    let kind: Kind

    static func trail(projectName: String, path: String, endsWithFile: Bool) -> [Self] {
        let parts = path.split(separator: "/").map(String.init)
        return [Self(label: projectName, path: "", kind: .project)] + parts.indices.map { index in
            Self(label: parts[index], path: parts[...index].joined(separator: "/"),
                 kind: endsWithFile && index == parts.count - 1 ? .file : .folder)
        }
    }

    /// Going up to a crumb keeps the deeper crumbs; any other path starts a new trail.
    static func retainedTrail(_ trail: String?, for path: String) -> String? {
        guard let trail else { return nil }
        return path.isEmpty || trail == path || trail.hasPrefix(path + "/") ? trail : nil
    }
}

struct WorkspaceFileText: Sendable {
    let text: String
    let writable: Bool
    let checkout: WorkspaceFileIdentity
    fileprivate let revision: FileRevision
    fileprivate let bytes: Data

    func matches(_ other: Self) -> Bool {
        checkout == other.checkout && revision == other.revision && bytes == other.bytes
    }
}

enum WorkspaceFilePreview: Sendable {
    case text(WorkspaceFileText)
    case largeText(WorkspaceLargeTextFile)
    case binary(prefix: Data, size: Int64)
    case sqlite(WorkspaceSQLiteFile)
    case archive(WorkspaceArchiveFile)
    case image(WorkspaceImageFile)
    case pdf(WorkspacePDFFile)
}

struct WorkspaceArchiveFile: Sendable {
    let id = UUID()
    let entries: [WorkspaceArchive.Entry]
    fileprivate let files: WorkspaceFiles
    fileprivate let path: String
    fileprivate let checkout: WorkspaceFileIdentity
    fileprivate let revision: FileContentRevision

    var size: Int64 { revision.file.size }

    func validate() throws {
        try files.validateArchive(self)
    }
}

struct WorkspaceSQLiteFile: Sendable {
    let id = UUID()
    let tables: [WorkspaceSQLite.Table]
    fileprivate let database: WorkspaceSQLite
    fileprivate let files: WorkspaceFiles
    fileprivate let path: String
    fileprivate let checkout: WorkspaceFileIdentity
    fileprivate let revision: FileContentRevision

    func page(table: Int, index: Int) throws -> WorkspaceSQLite.Page {
        guard tables.indices.contains(table) else { throw WorkspaceSQLiteError.unavailableTable }
        try files.validateSQLite(self)
        let page = try database.page(of: tables[table], index: index)
        try files.validateSQLite(self)
        return page
    }
}

struct WorkspaceLargeTextFile: Sendable {
    let id = UUID()
    fileprivate let files: WorkspaceFiles
    fileprivate let path: String
    fileprivate let revision: FileRevision

    var size: Int64 { revision.size }

    func page(containing line: Int64, after previous: WorkspaceLargeTextPage? = nil) throws -> WorkspaceLargeTextPage {
        try files.largeTextPage(self, containing: line, after: previous)
    }
}

struct WorkspaceLargeTextPage: Sendable {
    static let lineCount = 32
    static let lineByteLimit = 16 * 1024

    let firstLine: Int64
    let lines: [String]
    let hasClippedLines: Bool
    fileprivate let fileID: UUID
    fileprivate let nextOffset: Int64?

    var lastLine: Int64 { firstLine + Int64(lines.count) - 1 }
    var hasNext: Bool { nextOffset != nil }
}

enum WorkspaceLargeTextError: LocalizedError {
    case changed
    case invalidText
    case lineNotFound

    var errorDescription: String? {
        switch self {
        case .changed: String(localized: "The file changed on disk. Retry to reopen it.")
        case .invalidText: String(localized: "This part of the file is not valid UTF-8 text.")
        case .lineNotFound: String(localized: "There is no line with that number.")
        }
    }
}

struct WorkspaceFileDraft {
    let target: WorkspaceFileTarget
    let original: WorkspaceFileText
    var text: String

    var isEdited: Bool { !text.utf8.elementsEqual(original.text.utf8) }

    func save() throws -> WorkspaceFileText {
        guard isEdited else { return original }
        return try WorkspaceFiles(directory: target.location.directory).save(self)
    }
}

struct WorkspaceFiles: Sendable {
    static let textLimit = 1024 * 1024
    static let entryLimit = 20_000
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    private let root: URL

    init(directory: String) {
        root = URL(fileURLWithPath: Self.expandingSystemAlias(directory), isDirectory: true)
    }

    private static func expandingSystemAlias(_ path: String) -> String {
        // Foundation keeps these macOS aliases in otherwise resolved workspace paths.
        let systemAlias = ["/etc", "/tmp", "/var"].contains { path == $0 || path.hasPrefix($0 + "/") }
        return systemAlias ? "/private" + path : path
    }

    func tree() throws -> WorkspaceFileTree {
        let directory = try openRoot()
        defer { close(directory) }
        var entries: [WorkspaceFileEntry] = []
        var truncated = false
        try scan(directory, parent: "", depth: 0, entries: &entries, truncated: &truncated)
        return WorkspaceFileTree(entries: entries, truncated: truncated)
    }

    func directoryIdentity() throws -> WorkspaceFileIdentity {
        let directory = try openRoot()
        defer { close(directory) }
        return WorkspaceFileIdentity(try status(directory))
    }

    func imageBitmap(at path: String, maximumEdge: Int) throws -> CGImage {
        let absolute = Self.expandingSystemAlias(path)
        let relative: String
        if absolute.hasPrefix("/") {
            let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
            guard absolute.hasPrefix(prefix) else { throw WorkspaceFileError.unsupportedPath }
            relative = String(absolute.dropFirst(prefix.count))
        } else {
            relative = path
        }
        let components = relative.split(separator: "/", omittingEmptySubsequences: false).filter { $0 != "." }
        return try withParent(of: components.joined(separator: "/")) { folder, name in
            guard let format = WorkspaceMediaFormat(fileName: name), format != .pdf else { throw WorkspaceMediaError.image }
            let file = try openFile(in: folder, name: name)
            defer { close(file) }
            let metadata = try status(file)
            let limit = WorkspaceMediaFormat.byteLimit
            guard metadata.st_size <= limit else { throw WorkspaceMediaError.tooLarge }
            let data = try read(file, limit: limit + 1, cancellable: true)
            guard data.count <= limit else { throw WorkspaceMediaError.tooLarge }
            guard FileRevision(metadata) == FileRevision(try status(file)) else { throw WorkspaceFileError.changed }
            return try format.imageBitmap(data, maximumEdge: maximumEdge)
        }
    }

    func preview(_ path: String) throws -> WorkspaceFilePreview {
        let checkout = try directoryIdentity()
        return try withParent(of: path, checkout: checkout) { folder, name in
            let file = try openFile(in: folder, name: name)
            defer { close(file) }
            let metadata = try status(file)
            let header = try read(file, limit: WorkspaceSQLite.signatureLength, cancellable: true)
            if WorkspaceSQLite.recognizes(header, name: name) {
                let revision = FileContentRevision(metadata)
                guard metadata.st_size <= WorkspaceSQLite.byteLimit else { throw WorkspaceSQLiteError.tooLarge }
                try checkSQLiteSideFiles(in: folder, name: name)
                let bytes = try read(file, limit: WorkspaceSQLite.byteLimit + 1, after: header, cancellable: true)
                try checkSQLiteSideFiles(in: folder, name: name)
                guard bytes.count == metadata.st_size, FileContentRevision(try status(file)) == revision else {
                    throw WorkspaceSQLiteError.changed
                }
                let database = try WorkspaceSQLite(bytes: bytes)
                let source = WorkspaceSQLiteFile(tables: try database.tables(), database: database, files: self,
                                                 path: path, checkout: checkout, revision: revision)
                try validateSQLite(source)
                return .sqlite(source)
            }
            if let archive = WorkspaceArchive.Format(name: name) {
                let revision = FileContentRevision(metadata)
                guard metadata.st_size <= WorkspaceArchive.byteLimit else { throw WorkspaceArchiveError.tooLarge }
                let bytes = try read(file, limit: WorkspaceArchive.byteLimit + 1, after: header, cancellable: true)
                guard bytes.count == metadata.st_size, FileContentRevision(try status(file)) == revision else {
                    throw WorkspaceArchiveError.changed
                }
                let result = Result { try archive.read(bytes, name: name) }
                try validateArchive(path: path, checkout: checkout, revision: revision)
                return .archive(WorkspaceArchiveFile(entries: try result.get(), files: self, path: path,
                                                     checkout: checkout, revision: revision))
            }
            let media = WorkspaceMediaFormat(fileName: name)
            let limit = media == nil ? Self.textLimit : WorkspaceMediaFormat.byteLimit
            if media != nil, metadata.st_size > limit { throw WorkspaceMediaError.tooLarge }
            let data = try read(file, limit: limit + 1, after: header, cancellable: true)
            guard FileRevision(metadata) == FileRevision(try status(file)) else { throw WorkspaceFileError.changed }
            if let media {
                guard data.count <= limit else { throw WorkspaceMediaError.tooLarge }
                return try media.preview(data)
            }
            let large = metadata.st_size > Self.textLimit || data.count > Self.textLimit
            let prefix = large ? Data(data.prefix(Self.textLimit)) : data
            if let text = decode(prefix, truncated: large) {
                let revision = FileRevision(metadata)
                if large { return .largeText(WorkspaceLargeTextFile(files: self, path: path, revision: revision)) }
                return .text(WorkspaceFileText(text: text, writable: canWrite(in: folder, name: name),
                                               checkout: checkout, revision: revision, bytes: data))
            }
            return .binary(prefix: Data(data.prefix(4096)), size: metadata.st_size)
        }
    }

    fileprivate func validateSQLite(_ source: WorkspaceSQLiteFile) throws {
        do {
            try withParent(of: source.path, checkout: source.checkout) { folder, name in
                let file = try openFile(in: folder, name: name)
                defer { close(file) }
                try checkSQLiteSideFiles(in: folder, name: name)
                guard FileContentRevision(try status(file)) == source.revision else {
                    throw WorkspaceSQLiteError.changed
                }
            }
        } catch WorkspaceFileError.changed {
            throw WorkspaceSQLiteError.changed
        }
    }

    fileprivate func validateArchive(_ archive: WorkspaceArchiveFile) throws {
        try validateArchive(path: archive.path, checkout: archive.checkout, revision: archive.revision)
    }

    private func validateArchive(path: String, checkout: WorkspaceFileIdentity, revision: FileContentRevision) throws {
        do {
            try withParent(of: path, checkout: checkout) { folder, name in
                let file = try openFile(in: folder, name: name)
                defer { close(file) }
                guard FileContentRevision(try status(file)) == revision else { throw WorkspaceArchiveError.changed }
            }
        } catch WorkspaceFileError.changed, WorkspaceFileError.missing, WorkspaceFileError.unsupportedPath {
            throw WorkspaceArchiveError.changed
        }
    }

    private func checkSQLiteSideFiles(in folder: Int32, name: String) throws {
        for suffix in ["-journal", "-wal"] {
            var metadata = stat()
            if fstatat(folder, name + suffix, &metadata, AT_SYMLINK_NOFOLLOW) == 0 {
                throw WorkspaceSQLiteError.journaled
            }
            guard errno == ENOENT || errno == ENAMETOOLONG else { throw fileError() }
        }
    }

    fileprivate func largeTextPage(_ source: WorkspaceLargeTextFile, containing line: Int64,
                                   after previous: WorkspaceLargeTextPage?) throws -> WorkspaceLargeTextPage {
        guard line > 0 else { throw WorkspaceLargeTextError.lineNotFound }
        let pageSize = Int64(WorkspaceLargeTextPage.lineCount)
        let firstLine = line - (line - 1) % pageSize
        let nextOffset: Int64?
        if let previous, previous.fileID == source.id, previous.lastLine == firstLine - 1 {
            nextOffset = previous.nextOffset
        } else {
            nextOffset = nil
        }
        return try withParent(of: source.path) { folder, name in
            let file = try openFile(in: folder, name: name)
            defer { close(file) }
            guard FileRevision(try status(file)) == source.revision else { throw WorkspaceLargeTextError.changed }
            let result = try readLargeTextPage(file, source: source, firstLine: firstLine, offset: nextOffset)
            guard FileRevision(try status(file)) == source.revision else { throw WorkspaceLargeTextError.changed }
            try withParent(of: source.path) { currentFolder, currentName in
                let current = try openFile(in: currentFolder, name: currentName)
                defer { close(current) }
                guard FileRevision(try status(current)) == source.revision else { throw WorkspaceLargeTextError.changed }
            }
            guard line <= result.lastLine else { throw WorkspaceLargeTextError.lineNotFound }
            return result
        }
    }

    private func readLargeTextPage(_ file: Int32, source: WorkspaceLargeTextFile, firstLine: Int64,
                                   offset: Int64?) throws -> WorkspaceLargeTextPage {
        var position = offset ?? 0
        var line = offset == nil ? 1 : firstLine
        var lineStart = position
        var afterCR = false
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var bytes = [UInt8]()
        var lines = [String]()
        var clipped = false

        func appendLine() throws {
            let limit = WorkspaceLargeTextPage.lineByteLimit
            let truncated = bytes.count > limit
            guard let text = decode(Data(bytes.prefix(limit)), truncated: truncated, stripBOM: line == 1) else {
                throw WorkspaceLargeTextError.invalidText
            }
            lines.append(text)
            clipped = clipped || truncated
            bytes.removeAll(keepingCapacity: true)
        }

        // After a CR, consume the optional LF before recording the next line's offset.
        scan: while position < source.size {
            try Task.checkCancellation()
            let count = pread(file, &buffer, Int(min(Int64(buffer.count), source.size - position)), position)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw fileError() }
            guard count > 0 else { throw WorkspaceLargeTextError.changed }
            for byte in buffer.prefix(count) {
                if afterCR {
                    afterCR = false
                    if byte == 10 {
                        position += 1
                        lineStart = position
                        continue
                    }
                }
                if lines.count == WorkspaceLargeTextPage.lineCount { break scan }
                position += 1
                if byte == 10 || byte == 13 {
                    if line >= firstLine { try appendLine() }
                    line += 1
                    lineStart = position
                    afterCR = byte == 13
                } else if line >= firstLine, bytes.count <= WorkspaceLargeTextPage.lineByteLimit {
                    bytes.append(byte)
                }
            }
        }
        if line >= firstLine, position > lineStart { try appendLine() }
        return WorkspaceLargeTextPage(firstLine: firstLine, lines: lines, hasClippedLines: clipped,
                                      fileID: source.id, nextOffset: position < source.size ? position : nil)
    }

    fileprivate func save(_ draft: WorkspaceFileDraft) throws -> WorkspaceFileText {
        var bytes = Data()
        if draft.original.bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            bytes.append(contentsOf: [0xEF, 0xBB, 0xBF])
        }
        bytes.append(contentsOf: draft.text.utf8)
        guard bytes.count <= Self.textLimit else { throw WorkspaceFileError.tooLarge }

        return try withParent(of: draft.target.path, checkout: draft.original.checkout) { folder, name in
            let file = try openFile(in: folder, name: name)
            defer { close(file) }
            guard canWrite(in: folder, name: name) else { throw WorkspaceFileError.readOnly }
            try verify(file, matches: draft.original)

            let temporaryName = ".tncode-save-\(UUID().uuidString)"
            let temporary = openat(folder, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard temporary >= 0 else { throw fileError() }
            defer {
                close(temporary)
                unlinkat(folder, temporaryName, 0)
            }

            guard fcopyfile(file, temporary, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
                throw fileError()
            }
            try write(temporary, bytes: bytes)
            guard fsync(temporary) == 0 else { throw fileError() }
            let updated = FileRevision(try status(temporary))

            try withParent(of: draft.target.path, checkout: draft.original.checkout) { currentFolder, currentName in
                guard WorkspaceFileIdentity(try status(folder)) == WorkspaceFileIdentity(try status(currentFolder)) else {
                    throw WorkspaceFileError.changed
                }
                let current = try openFile(in: currentFolder, name: currentName)
                defer { close(current) }
                try verify(current, matches: draft.original)
                guard canWrite(in: currentFolder, name: currentName) else { throw WorkspaceFileError.readOnly }
                guard renameat(folder, temporaryName, currentFolder, currentName) == 0 else { throw fileError() }
            }
            return WorkspaceFileText(text: draft.text, writable: true, checkout: draft.original.checkout,
                                     revision: updated, bytes: bytes)
        }
    }

    func fileURL(_ path: String, checkout: WorkspaceFileIdentity? = nil) throws -> URL {
        try withParent(of: path, checkout: checkout) { folder, name in
            let file = try openFile(in: folder, name: name)
            close(file)
            return root.appendingPathComponent(path)
        }
    }

    /// A regular file or folder inside the workspace, checked without following links. "" is the workspace folder.
    func itemURL(_ path: String) throws -> URL {
        guard !path.isEmpty else {
            close(try openRoot())
            return root
        }
        try validateMentionPath(path)
        return root.appendingPathComponent(path)
    }

    enum SearchText {
        case text(String)
        case skipped
        case tooLarge
    }

    func searchText(_ path: String, checkout: WorkspaceFileIdentity, budget: inout Int) throws -> SearchText {
        try readText(path, checkout: checkout, limit: min(Self.textLimit, budget), budget: &budget)
    }

    func previewHTML(_ path: String, limit: Int = Self.textLimit) throws -> String {
        var budget = limit
        guard case .text(let html) = try readText(path, checkout: nil, limit: limit, budget: &budget) else {
            throw WorkspaceFileError.unsupportedPath
        }
        return html
    }

    private func readText(_ path: String, checkout: WorkspaceFileIdentity?, limit: Int, budget: inout Int) throws -> SearchText {
        try withParent(of: path, checkout: checkout) { folder, name in
            let file = try openFile(in: folder, name: name)
            defer { close(file) }
            if WorkspaceMediaFormat(fileName: name) != nil { return .skipped }
            let metadata = try status(file)
            guard metadata.st_size <= limit else { return .tooLarge }
            let bytes = try read(file, limit: limit + 1, cancellable: true)
            budget -= bytes.count
            guard bytes.count <= limit, FileRevision(metadata) == FileRevision(try status(file)),
                  let text = decode(bytes, truncated: false) else { return .skipped }
            return .text(text)
        }
    }

    func validateMentionPath(_ path: String) throws {
        try withParent(of: path) { folder, name in
            var metadata = stat()
            guard fstatat(folder, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else { throw fileError() }
            switch metadata.st_mode & S_IFMT {
            case S_IFREG, S_IFDIR: break
            default: throw WorkspaceFileError.unsupportedPath
            }
        }
    }

    private func scan(_ folder: Int32, parent: String, depth: Int, entries: inout [WorkspaceFileEntry],
                      truncated: inout Bool) throws {
        guard depth < 64, entries.count < Self.entryLimit else {
            truncated = true
            return
        }
        let copy = dup(folder)
        guard copy >= 0 else { throw fileError() }
        guard let stream = fdopendir(copy) else {
            close(copy)
            throw fileError()
        }
        defer { closedir(stream) }

        var children: [WorkspaceFileEntry] = []
        while entries.count + children.count < Self.entryLimit {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw fileError() }
                break
            }
            let name = withUnsafeBytes(of: &item.pointee.d_name) {
                String(bytes: $0.prefix(Int(item.pointee.d_namlen)), encoding: .utf8)
            }
            guard let name, Self.allowsComponent(name) else { continue }
            var metadata = stat()
            guard fstatat(folder, name, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let kind: WorkspaceFileEntry.Kind
            switch metadata.st_mode & S_IFMT {
            case S_IFDIR: kind = .folder
            case S_IFREG: kind = .file
            case S_IFLNK: kind = .link
            default: continue
            }
            children.append(.init(path: parent.isEmpty ? name : parent + "/" + name, kind: kind))
        }
        for entry in children.sorted(by: Self.treeOrder) {
            guard entries.count < Self.entryLimit else {
                truncated = true
                return
            }
            let index = entries.endIndex
            entries.append(entry)
            if entry.kind == .folder {
                let child = openat(folder, entry.name, Self.directoryFlags)
                guard child >= 0 else { continue }
                defer { close(child) }
                try scan(child, parent: entry.path, depth: depth + 1, entries: &entries, truncated: &truncated)
                entries[index].descendantCount = entries.count - index - 1
            }
        }
        if children.count == Self.entryLimit { truncated = true }
    }

    private static func treeOrder(_ lhs: WorkspaceFileEntry, _ rhs: WorkspaceFileEntry) -> Bool {
        if (lhs.kind == .folder) != (rhs.kind == .folder) { return lhs.kind == .folder }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    private static func allowsComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".." &&
            component.lowercased() != ".git" && !component.utf8.contains(0)
    }

    private func openRoot() throws -> Int32 {
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard directory >= 0 else { throw fileError() }
        return directory
    }

    private func withParent<T>(of path: String, checkout: WorkspaceFileIdentity? = nil,
                               _ use: (Int32, String) throws -> T) throws -> T {
        let parts = path.components(separatedBy: "/")
        guard let name = parts.last, parts.allSatisfy(Self.allowsComponent) else {
            throw WorkspaceFileError.unsupportedPath
        }
        var directory = try openRoot()
        defer { close(directory) }
        if let checkout, try WorkspaceFileIdentity(status(directory)) != checkout {
            throw WorkspaceFileError.changed
        }
        for part in parts.dropLast() {
            let child = openat(directory, part, Self.directoryFlags)
            guard child >= 0 else { throw fileError() }
            close(directory)
            directory = child
        }
        return try use(directory, name)
    }

    private func openFile(in folder: Int32, name: String) throws -> Int32 {
        let file = openat(folder, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw fileError() }
        do {
            guard try status(file).st_mode & S_IFMT == S_IFREG else { throw WorkspaceFileError.unsupportedPath }
            return file
        } catch {
            close(file)
            throw error
        }
    }

    private func verify(_ file: Int32, matches original: WorkspaceFileText) throws {
        guard FileRevision(try status(file)) == original.revision,
              try read(file, limit: Self.textLimit + 1) == original.bytes,
              FileRevision(try status(file)) == original.revision else { throw WorkspaceFileError.changed }
    }

    private func canWrite(in folder: Int32, name: String) -> Bool {
        faccessat(folder, name, W_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 &&
            faccessat(folder, ".", W_OK | X_OK, AT_EACCESS) == 0
    }

    private func status(_ descriptor: Int32) throws -> stat {
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else { throw fileError() }
        return metadata
    }

    private func read(_ descriptor: Int32, limit: Int, after prefix: Data = Data(), cancellable: Bool = false) throws -> Data {
        var data = prefix
        var buffer = [UInt8](repeating: 0, count: min(limit, 64 * 1024))
        while data.count < limit {
            if cancellable { try Task.checkCancellation() }
            let count = Darwin.read(descriptor, &buffer, min(buffer.count, limit - data.count))
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw fileError() }
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }

    private func write(_ descriptor: Int32, bytes: Data) throws {
        try bytes.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { return }
            var written = 0
            while written < buffer.count {
                let count = Darwin.write(descriptor, start + written, buffer.count - written)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw fileError() }
                written += count
            }
        }
    }

    private func decode(_ data: Data, truncated: Bool, stripBOM: Bool = true) -> String? {
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let bytes = stripBOM && data.starts(with: bom) ? data.dropFirst(3) : data[...]
        guard !bytes.contains(where: { $0 < 32 && !(9...13).contains($0) }) else { return nil }
        for trailing in 0...(truncated ? 3 : 0) {
            let input = bytes.dropLast(trailing)
            if let text = String(bytes: input, encoding: .utf8) {
                // Foundation strips a leading U+FEFF even when it is part of a later line.
                return !stripBOM && input.starts(with: bom) ? "\u{FEFF}" + text : text
            }
        }
        return nil
    }

    private func fileError() -> any Error {
        switch errno {
        case ENOENT: WorkspaceFileError.missing
        case ELOOP, ENOTDIR: WorkspaceFileError.unsupportedPath
        case EROFS: WorkspaceFileError.readOnly
        default: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

struct WorkspaceFileIdentity: Hashable, Sendable {
    private let device: dev_t
    private let inode: ino_t

    fileprivate init(_ metadata: stat) {
        device = metadata.st_dev
        inode = metadata.st_ino
    }
}

private struct FileRevision: Equatable, Sendable {
    let identity: WorkspaceFileIdentity
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    init(_ metadata: stat) {
        identity = WorkspaceFileIdentity(metadata)
        size = metadata.st_size
        modifiedSeconds = metadata.st_mtimespec.tv_sec
        modifiedNanoseconds = metadata.st_mtimespec.tv_nsec
    }
}

struct FileContentRevision: Equatable, Sendable {
    fileprivate let file: FileRevision
    private let changedSeconds: Int
    private let changedNanoseconds: Int

    init(_ metadata: stat) {
        file = FileRevision(metadata)
        changedSeconds = metadata.st_ctimespec.tv_sec
        changedNanoseconds = metadata.st_ctimespec.tv_nsec
    }
}

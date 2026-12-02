import Foundation

struct PullRequestGuideSettings: Codable, Equatable {
    var isEnabled = false
    var model: ModelSettings?
    var instructions = ""
}

struct PullRequestGuide: Codable, Equatable {
    struct Attention: Codable, Equatable {
        enum Kind: String, Codable { case tradeoff, contract, product, risk, accessibility }
        let kind: Kind
        let note: String
    }

    struct Anchor: Codable, Equatable {
        enum Side: String, Codable { case new, old }
        let path: String
        let side: Side
        let start: Int
        let end: Int
        let caption: String
    }

    struct Excerpt: Codable, Equatable {
        let anchor: Anchor
        let lines: [String]
    }

    struct File: Codable, Equatable {
        let path: String
        let note: String
    }

    struct Note: Codable, Equatable {
        let path: String
        let line: Int
        let title: String
        let body: String
    }

    struct Stop: Codable, Equatable {
        let title: String
        let summary: String
        let attention: Attention?
        let excerpts: [Excerpt]
        let files: [File]
        let notes: [Note]
        let questions: [String]
    }

    let reference: GitHubPullRequestReference
    let headOID: String
    let generatedAt: Date
    let model: ModelSettings
    let limitedContext: Bool
    let stops: [Stop]

    var position = 0
    var seen: Set<Int> = []

    mutating func visit(_ next: Int) {
        guard stops.indices.contains(next) else { return }
        if next > position { seen.insert(position) }
        position = next
    }

    func question(_ text: String, at index: Int) -> String {
        let stop = stops[index]
        let excerpts = stop.excerpts.map { excerpt in
            let anchor = excerpt.anchor
            return "- " + anchor.path + ":" + String(anchor.start) + "-" + String(anchor.end)
                + " (" + anchor.side.rawValue + " side)"
        }
        let references = excerpts + stop.files.map { "- " + $0.path }
        return """
            In PR \(reference.url.absoluteString) at head \(headOID), I’m reading review guide stop \(index + 1) (“\(stop.title)”).

            \(text)

            \(references.joined(separator: "\n"))
            """
    }
}

enum PullRequestGuideError: LocalizedError {
    case disabled, noFiles, invalidResponse, invalidSavedGuide, unsupportedModel, noWorkspace, workerExited

    var errorDescription: String? {
        switch self {
        case .disabled: String(localized: "Turn on review guides in Settings › Source control & issues.")
        case .noFiles: String(localized: "There are no changed files available for a review guide.")
        case .invalidResponse: String(localized: "The model didn’t return a valid guide anchored to this pull request. Try again.")
        case .invalidSavedGuide: String(localized: "The saved review guide could not be read. Write a new guide to replace it.")
        case .unsupportedModel: String(localized: "Choose a different review guide model in Settings › Source control & issues.")
        case .noWorkspace: String(localized: "Open a workspace before writing a review guide.")
        case .workerExited: String(localized: "The model helper exited while writing the review guide. Try again.")
        }
    }
}

struct PullRequestGuideState {
    enum Run {
        case idle, running(headOID: String), failed(Error, headOID: String? = nil)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }
    }

    var guide: PullRequestGuide?
    var run: Run = .idle
    var runUpdatedAt: Date?
}

struct PullRequestGuideInput: Encodable {
    struct File: Encodable {
        let path: String
        let previousPath: String?
        let status: String
        let additions: Int
        let deletions: Int
        let patch: String?
    }

    let reference: GitHubPullRequestReference
    let headOID: String
    let baseOID: String
    let title: String
    let description: String
    let fileCount: Int
    let limitedContext: Bool
    let files: [File]

    static let pageLimit = 3
    private static let patchBudget = 64 * 1024

    static func load(
        reader: GitHubReader, details: GitHubPullRequestDetails
    ) async throws -> (Self, GitHubPullRequestFileRevision) {
        let revision = try await reader.fileRevision(for: details.reference)
        guard revision.head.sha == details.headOID else { throw GitHubPullRequestFilesError.revisionChanged }
        var files: [GitHubPullRequestFile] = []
        var page: Int? = 1
        for _ in 0..<pageLimit {
            guard let number = page else { break }
            let fetched = try await reader.pullRequestFilePage(for: details.reference, revision: revision, page: number)
            files += fetched.files
            page = fetched.nextPage
        }
        guard try await reader.fileRevision(for: details.reference) == revision else {
            throw GitHubPullRequestFilesError.revisionChanged
        }
        return (try Self(details: details, revision: revision, files: files), revision)
    }

    init(details: GitHubPullRequestDetails, revision: GitHubPullRequestFileRevision, files source: [GitHubPullRequestFile]) throws {
        reference = details.reference
        headOID = revision.head.sha
        baseOID = revision.base.sha
        title = Self.bounded(details.pullRequest.title, bytes: 1_024)
        description = Self.bounded(details.body, bytes: 8_192)
        fileCount = revision.changedFiles

        var remaining = Self.patchBudget
        var limited = title != details.pullRequest.title || description != details.body
        var paths = Set<Data>()
        let files = source.prefix(Self.pageLimit * GitHubPullRequestFilePage.pageSize).compactMap { file -> File? in
            guard Self.safePath(file.path), paths.insert(Data(file.path.utf8)).inserted else { return nil }
            let patch: String?
            if case let .text(text, partial) = file.patch, text.utf8.count <= remaining {
                patch = text
                remaining -= text.utf8.count
                limited = limited || partial
            } else {
                patch = nil
                limited = true
            }
            return File(path: file.path, previousPath: file.previousPath.flatMap { Self.safePath($0) ? $0 : nil },
                        status: Self.bounded(file.status, bytes: 32), additions: file.additions, deletions: file.deletions, patch: patch)
        }
        guard !files.isEmpty else { throw PullRequestGuideError.noFiles }
        self.files = files
        limitedContext = limited || files.count < fileCount
    }

    static func safePath(_ path: String) -> Bool {
        guard path.utf8.count <= 512, !path.contains("\\"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != ".." && $0 != "."
        } && !path.isEmpty
    }

    static func bounded(_ text: String, bytes: Int) -> String {
        if text.utf8.count <= bytes { return text }
        return String(decoding: text.utf8.prefix(bytes), as: UTF8.self)
    }

    func guide(from reply: String, model: ModelSettings, date: Date) throws -> PullRequestGuide {
        guard reply.utf8.count <= 128 * 1024,
              let result = try? JSONDecoder().decode(ModelReply.self, from: Data(reply.utf8)) else {
            throw PullRequestGuideError.invalidResponse
        }
        let changedPaths = Set(files.map { Data($0.path.utf8) })
        let hunksByPath = Dictionary(uniqueKeysWithValues: files.map { (Data($0.path.utf8), DiffHunk.read($0.patch)) })
        var covered = Set<Data>()
        let stops = result.stops.prefix(8).compactMap { stop -> PullRequestGuide.Stop? in
            let title = Self.prose(stop.title, bytes: 256)
            guard !title.isEmpty else { return nil }
            let excerpts = stop.excerpts.compactMap { anchor -> PullRequestGuide.Excerpt? in
                guard anchor.start > 0, anchor.end >= anchor.start,
                      anchor.end - anchor.start < 25,
                      let hunks = hunksByPath[Data(anchor.path.utf8)],
                      let lines = hunks.lazy.compactMap({ $0.lines(for: anchor) }).first else { return nil }
                let caption = Self.prose(anchor.caption, bytes: 512)
                let validated = PullRequestGuide.Anchor(path: anchor.path, side: anchor.side, start: anchor.start,
                                                        end: anchor.end, caption: caption)
                return .init(anchor: validated, lines: lines)
            }.prefix(3)
            let excerptPaths = Set(excerpts.map { Data($0.anchor.path.utf8) })
            var listed = Set<Data>()
            let related = stop.files.compactMap { file -> PullRequestGuide.File? in
                let path = Data(file.path.utf8)
                guard changedPaths.contains(path), !excerptPaths.contains(path), listed.insert(path).inserted else { return nil }
                return .init(path: file.path, note: Self.prose(file.note, bytes: 512))
            }
            let notes = stop.notes.compactMap { note -> PullRequestGuide.Note? in
                let title = Self.prose(note.title, bytes: 256)
                guard !title.isEmpty, excerpts.contains(where: {
                    $0.anchor.path.utf8.elementsEqual(note.path.utf8) && ($0.anchor.start...$0.anchor.end).contains(note.line)
                }) else { return nil }
                return .init(path: note.path, line: note.line, title: title, body: Self.prose(note.body, bytes: 1_024))
            }.prefix(3)
            let questions = stop.questions.map { Self.prose($0, bytes: 512) }.filter { !$0.isEmpty }.prefix(2)
            let attention = stop.attention.flatMap { attention -> PullRequestGuide.Attention? in
                let note = Self.prose(attention.note, bytes: 1_024)
                return note.isEmpty ? nil : .init(kind: attention.kind, note: note)
            }
            let summary = Self.prose(stop.summary, bytes: 2_048)
            guard !excerpts.isEmpty || !related.isEmpty || !summary.isEmpty else { return nil }
            covered.formUnion(excerptPaths)
            covered.formUnion(listed)
            return .init(title: title, summary: summary, attention: attention, excerpts: Array(excerpts),
                         files: related, notes: Array(notes), questions: Array(questions))
        }
        guard !covered.isEmpty else { throw PullRequestGuideError.invalidResponse }
        return PullRequestGuide(reference: reference, headOID: headOID, generatedAt: date, model: model,
                                limitedContext: limitedContext || covered != changedPaths, stops: stops)
    }

    private static func prose(_ text: String, bytes: Int) -> String {
        bounded(text.replacingOccurrences(of: "\0", with: ""), bytes: bytes)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct ModelReply: Decodable {
        struct Stop: Decodable {
            let title: String
            let summary: String
            let attention: PullRequestGuide.Attention?
            let excerpts: [PullRequestGuide.Anchor]
            let files: [PullRequestGuide.File]
            let notes: [PullRequestGuide.Note]
            let questions: [String]
        }
        let stops: [Stop]
    }
}

private struct DiffHunk {
    var old: [Int: String] = [:]
    var new: [Int: String] = [:]

    func lines(for anchor: PullRequestGuide.Anchor) -> [String]? {
        let side = anchor.side == .new ? new : old
        let lines = (anchor.start...anchor.end).compactMap { side[$0] }
        return lines.count == anchor.end - anchor.start + 1 ? lines : nil
    }

    static func read(_ patch: String?) -> [Self] {
        guard let patch else { return [] }
        var segments = patch.components(separatedBy: "\n")[...]
        if segments.last == "" { segments.removeLast() }
        var hunks: [Self] = []
        while let header = segments.popFirst() {
            let body = segments.prefix { !$0.hasPrefix("@@") }
            segments = segments.dropFirst(body.count)
            if let hunk = read(header: header, body: body) { hunks.append(hunk) }
        }
        return hunks
    }

    private static func read(header: String, body: ArraySlice<String>) -> Self? {
        guard let match = header.wholeMatch(of: #/^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@.*$/#),
              let oldStart = Int(match.1), let newStart = Int(match.3),
              let oldCount = Int(match.2 ?? "1"), let newCount = Int(match.4 ?? "1"),
              oldCount <= body.count, newCount <= body.count,
              oldStart <= Int(Int32.max) - oldCount, newStart <= Int(Int32.max) - newCount,
              oldCount == 0 || oldStart > 0, newCount == 0 || newStart > 0 else { return nil }
        var hunk = Self()
        var oldLine = oldStart
        var newLine = newStart
        for line in body {
            let text = String(line.dropFirst())
            switch line.first {
            case "-": hunk.old[oldLine] = text; oldLine += 1
            case "+": hunk.new[newLine] = text; newLine += 1
            case " ":
                hunk.old[oldLine] = text
                hunk.new[newLine] = text
                oldLine += 1
                newLine += 1
            case "\\" where line == "\\ No newline at end of file": break
            default: return nil
            }
        }
        return oldLine - oldStart == oldCount && newLine - newStart == newCount ? hunk : nil
    }
}

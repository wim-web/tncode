import CryptoKit
import Foundation

struct PullRequestCodeReveal: Equatable, Sendable {
    enum File: Equatable, Sendable {
        case path(String)
        case digest(String)

        func matches(_ file: GitHubPullRequestFile) -> Bool {
            switch self {
            case .path(let path):
                return file.path == path || file.previousPath == path
            case .digest(let digest):
                return [file.path, file.previousPath].compactMap { $0 }.contains { path in
                    let bytes = Data(path.utf8)
                    let hash: [UInt8]
                    if digest.count == 32 {
                        hash = Array(Insecure.MD5.hash(data: bytes))
                    } else {
                        hash = Array(SHA256.hash(data: bytes))
                    }
                    return digest == hash.map { String(format: "%02x", $0) }.joined()
                }
            }
        }
    }

    struct Target: Equatable, Sendable {
        var file: File?
        var start: PullRequestDiff.LineAddress?
        var end: PullRequestDiff.LineAddress?
        var commit: String?
        var choosesScope = false
    }

    private let id = UUID()
    private let source: Source

    private enum Source: Equatable, Sendable {
        case path(Target)
        case url(URL)
    }

    init(path: String, line: Int? = nil, side: PullRequestLineComment.Side = .right) {
        source = .path(Target(file: .path(path), start: line.flatMap {
            $0 > 0 ? PullRequestDiff.LineAddress(side: side, number: $0) : nil
        }, choosesScope: true))
    }

    init(url: URL) {
        source = .url(url)
    }

    init(commit: String) {
        source = .path(Target(commit: commit, choosesScope: true))
    }

    func target(in reference: GitHubPullRequestReference) -> Target? {
        switch source {
        case .path(let target): return target
        case .url(let url):
            guard let link = GitHubPullRequestReference.webLink(url.absoluteString), link.reference == reference else {
                return nil
            }
            let commit = link.subpath.wholeMatch(of: #/\/(?:commits|files|changes)\/([0-9a-fA-F]{40})\/?/#)?.1.lowercased()
            guard commit != nil || ["", "/", "/files", "/files/", "/changes", "/changes/"].contains(link.subpath) else {
                return nil
            }
            guard let fragment = url.fragment?.removingPercentEncoding,
                  let match = fragment.wholeMatch(of: #/diff-([0-9a-fA-F]{64}|[0-9a-fA-F]{32})(?:([LR])([0-9]+)(?:-([LR])?([0-9]+))?)?/#) else {
                return Target(commit: commit, choosesScope: true)
            }
            let start = Self.address(side: match.2, line: match.3)
            return Target(file: .digest(match.1.lowercased()), start: start,
                          end: Self.address(side: match.4 ?? match.2, line: match.5), commit: commit, choosesScope: true)
        }
    }

    static func anchor(path: String, start: PullRequestDiff.LineAddress, end: PullRequestDiff.LineAddress) -> String {
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        func suffix(_ address: PullRequestDiff.LineAddress) -> String {
            "\(address.side == .left ? "L" : "R")\(address.number)"
        }
        return "diff-" + digest + suffix(start) + (start == end ? "" : "-" + suffix(end))
    }

    private static func address(side: Substring?, line: Substring?) -> PullRequestDiff.LineAddress? {
        guard let side, let line, let number = Int(line), number > 0 else { return nil }
        return PullRequestDiff.LineAddress(side: side == "L" ? .left : .right, number: number)
    }
}

struct PullRequestDiff: Sendable {
    struct LineAddress: Hashable, Sendable {
        let side: PullRequestLineComment.Side
        let number: Int
    }

    struct Line: Identifiable, Sendable {
        enum Kind: Sendable { case context, addition, removal }

        let id: Int
        let kind: Kind
        let text: String
        let old: Int?
        let new: Int?

        func address(on side: PullRequestLineComment.Side) -> LineAddress? {
            (side == .left ? old : new).map { LineAddress(side: side, number: $0) }
        }

        var addresses: [LineAddress] { [.left, .right].compactMap(address(on:)) }

        var marker: String {
            switch kind {
            case .context: " "
            case .addition: "+"
            case .removal: "-"
            }
        }
    }

    struct Hunk: Identifiable, Sendable {
        let id: Int
        let header: String
        let old: Range<Int>
        let new: Range<Int>
        fileprivate(set) var lines: [Line] = []
    }

    struct Row: Identifiable, Sendable {
        let old: Line?
        let new: Line?

        var id: Int { old?.id ?? new?.id ?? -1 }
        var addresses: [LineAddress] {
            [old?.address(on: .left), new?.address(on: .right)].compactMap { $0 }
        }
    }

    struct Selection: Sendable {
        let start: LineAddress
        let end: LineAddress
        let lines: [Line]

        func contains(_ address: LineAddress) -> Bool {
            address.side == start.side && (start.number...end.number).contains(address.number)
        }

        func reviewComment(path: String, head: String, body: String) -> PullRequestLineComment {
            PullRequestLineComment(
                id: UUID(), headOID: head, path: path, line: end.number, side: end.side,
                startLine: start == end ? nil : start.number, startSide: start == end ? nil : start.side, body: body
            )
        }
    }

    let hunks: [Hunk]
    let hasCompleteHunks: Bool

    init(_ patch: String) {
        var hunks: [Hunk] = []
        var old = 0
        var new = 0
        var oldRemaining = 0
        var newRemaining = 0
        var complete = true
        for (index, raw) in patch.components(separatedBy: "\n").enumerated() {
            let line = raw.last == "\r" ? String(raw.dropLast()) : raw
            if line.hasPrefix("@@") {
                if oldRemaining != 0 || newRemaining != 0 { complete = false }
                oldRemaining = 0
                newRemaining = 0
                guard let header = line.prefixMatch(of: #/@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@/#),
                      let oldStart = Int32(header.1), let newStart = Int32(header.3),
                      let oldCount = Int32(header.2 ?? "1"), let newCount = Int32(header.4 ?? "1"),
                      oldCount == 0 || oldStart > 0, newCount == 0 || newStart > 0,
                      oldCount > 0 || newCount > 0 else {
                    complete = false
                    continue
                }
                old = Int(oldStart) + (oldCount == 0 ? 1 : 0)
                new = Int(newStart) + (newCount == 0 ? 1 : 0)
                oldRemaining = Int(oldCount)
                newRemaining = Int(newCount)
                hunks.append(Hunk(id: index, header: line,
                                  old: old..<(old + oldRemaining), new: new..<(new + newRemaining)))
                continue
            }
            guard !hunks.isEmpty else { continue }
            let text = String(line.dropFirst())
            let entry: Line
            switch line.first {
            case " " where oldRemaining > 0 && newRemaining > 0:
                entry = Line(id: index, kind: .context, text: text, old: old, new: new)
                old += 1
                new += 1
                oldRemaining -= 1
                newRemaining -= 1
            case "-" where oldRemaining > 0:
                entry = Line(id: index, kind: .removal, text: text, old: old, new: nil)
                old += 1
                oldRemaining -= 1
            case "+" where newRemaining > 0:
                entry = Line(id: index, kind: .addition, text: text, old: nil, new: new)
                new += 1
                newRemaining -= 1
            default:
                if !line.isEmpty, line != "\\ No newline at end of file" { complete = false }
                continue
            }
            hunks[hunks.count - 1].lines.append(entry)
        }
        self.hunks = hunks
        self.hasCompleteHunks = complete && oldRemaining == 0 && newRemaining == 0 && !hunks.isEmpty
    }

    func selection(from first: LineAddress, to last: LineAddress) -> Selection? {
        guard first.side == last.side else { return nil }
        let start = first.number <= last.number ? first : last
        let end = first.number <= last.number ? last : first
        for hunk in hunks {
            let lines = hunk.lines.filter { line in
                guard let address = line.address(on: start.side) else { return false }
                return (start.number...end.number).contains(address.number)
            }
            if lines.first?.address(on: start.side) == start && lines.last?.address(on: end.side) == end {
                return Selection(start: start, end: end, lines: lines)
            }
        }
        return nil
    }

    static func patch(for file: GitHubPullRequestFile, in diff: String) -> GitHubPullRequestFile.Patch {
        let old = "a/" + (file.previousPath ?? file.path)
        let new = "b/" + file.path
        let headers = Set(["diff --git \(old) \(new)", "diff --git \(quotedPath(old)) \(quotedPath(new))"])
        var matched = false
        var binary = false
        var body: [String] = []
        var bodyBytes = 0
        var clipped = false
        for raw in diff.components(separatedBy: "\n") {
            let line = raw.last == "\r" ? String(raw.dropLast()) : raw
            if line.hasPrefix("diff --git ") {
                if matched { break }
                matched = headers.contains(line)
            } else if matched {
                if body.isEmpty && (line.hasPrefix("Binary files ") || line == "GIT binary patch") {
                    binary = true
                    break
                }
                if !body.isEmpty || line.hasPrefix("@@ ") {
                    bodyBytes += line.utf8.count + 1
                    if bodyBytes > 512 * 1024 || body.count >= 10_000 { return .tooLarge }
                    let prefix = line.prefix(2_048)
                    if prefix.endIndex != line.endIndex {
                        clipped = true
                        body.append(String(prefix) + "…")
                    } else {
                        body.append(line)
                    }
                }
            }
        }
        if binary { return .binary }
        guard !body.isEmpty else { return file.patch }
        let text = body.joined(separator: "\n")
        return clipped ? .text(text, partial: true) : file.textPatch(text)
    }

    private static func quotedPath(_ path: String) -> String {
        var quoted = false
        let bytes = path.utf8.map { byte in
            switch byte {
            case 34, 92:
                quoted = true
                return "\\" + String(UnicodeScalar(byte))
            case 9:
                quoted = true
                return "\\t"
            case 10:
                quoted = true
                return "\\n"
            case 13:
                quoted = true
                return "\\r"
            case 32...126:
                return String(UnicodeScalar(byte))
            default:
                quoted = true
                return String(format: "\\%03o", byte)
            }
        }.joined()
        return quoted ? "\"" + bytes + "\"" : bytes
    }
}

extension PullRequestDiff.Hunk {
    func rows(split: Bool, ignoringWhitespace: Bool,
              preserving addresses: Set<PullRequestDiff.LineAddress> = []) -> [PullRequestDiff.Row] {
        typealias Row = PullRequestDiff.Row
        guard split || ignoringWhitespace else {
            return lines.map { Row(old: $0.old == nil ? nil : $0, new: $0.new == nil ? nil : $0) }
        }

        var result: [Row] = []
        var removals: [PullRequestDiff.Line] = []
        var additions: [PullRequestDiff.Line] = []

        func flush() {
            for index in 0..<max(removals.count, additions.count) {
                let old = index < removals.count ? removals[index] : nil
                let new = index < additions.count ? additions[index] : nil
                let row = Row(old: old, new: new)
                if ignoringWhitespace, (old?.text ?? "").filter({ !$0.isWhitespace }) == (new?.text ?? "").filter({ !$0.isWhitespace }),
                   addresses.isDisjoint(with: row.addresses) {
                    continue
                }
                if split {
                    result.append(row)
                } else {
                    if let old { result.append(Row(old: old, new: nil)) }
                    if let new { result.append(Row(old: nil, new: new)) }
                }
            }
            removals.removeAll(keepingCapacity: true)
            additions.removeAll(keepingCapacity: true)
        }

        for line in lines {
            switch line.kind {
            case .removal: removals.append(line)
            case .addition: additions.append(line)
            case .context:
                flush()
                result.append(Row(old: line, new: line))
            }
        }
        flush()
        return split ? result : result.sorted { $0.id < $1.id }
    }
}

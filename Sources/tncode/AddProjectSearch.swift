import Foundation

/// A repository that matched what was typed in Add project, with the characters to underline.
struct AddProjectMatch: Equatable, Identifiable {
    let repository: GhqRepository
    /// Character offsets in `repository.name`.
    let nameHighlights: [Int]
    /// Character offsets in `repository.location`.
    let locationHighlights: [Int]

    var id: String { repository.id }
}

/// What the text in Add project asks for.
enum AddProjectQuery: Equatable {
    /// A filter for ghq's repositories; empty shows them all.
    case search(String)
    /// A Git URL to clone with `ghq get`.
    case remote(GhqRemote)
    /// Text that starts like a Git URL but cannot be cloned.
    case invalidRemote(String)
    /// A folder path starting with `/` or `~`.
    case folder(URL)

    init(_ text: String, allowsRemote: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") || trimmed == "~" || trimmed.hasPrefix("~/") {
            let path = (trimmed as NSString).expandingTildeInPath
            self = .folder(URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL)
            return
        }
        if allowsRemote {
            do {
                if let remote = try GhqRemote.parse(trimmed) {
                    self = .remote(remote)
                    return
                }
            } catch {
                self = .invalidRemote(error.localizedDescription)
                return
            }
        }
        self = .search(trimmed)
    }
}

enum AddProjectSearch {
    /// ghq's repositories that contain `query` as a subsequence, best first: matches in the name before matches
    /// that need the host or owner, then tighter matches, then shorter names.
    static func matches(_ query: String, in repositories: [GhqRepository]) -> [AddProjectMatch] {
        let needle = query.lowercased().filter { !$0.isWhitespace }.map { $0 }
        guard !needle.isEmpty else {
            return repositories.map { AddProjectMatch(repository: $0, nameHighlights: [], locationHighlights: []) }
        }
        var ranked: [(match: AddProjectMatch, tier: Int, score: Int)] = []
        for repository in repositories {
            if let found = fuzzy(needle, in: repository.name) {
                ranked.append((AddProjectMatch(repository: repository, nameHighlights: found.positions, locationHighlights: []),
                               0, found.score))
            } else if let found = fuzzy(needle, in: repository.relativePath) {
                let split = repository.location.count
                let location = found.positions.filter { $0 < split }
                let name = found.positions.filter { $0 > split }.map { $0 - split - 1 }
                ranked.append((AddProjectMatch(repository: repository, nameHighlights: name, locationHighlights: location),
                               1, found.score))
            }
        }
        return ranked.sorted { left, right in
            if left.tier != right.tier { return left.tier < right.tier }
            if left.score != right.score { return left.score > right.score }
            let leftName = left.match.repository.name, rightName = right.match.repository.name
            if leftName.count != rightName.count { return leftName.count < rightName.count }
            return left.match.repository.relativePath < right.match.repository.relativePath
        }
        .map(\.match)
    }

    /// The best placement of `needle` (lowercased) as a subsequence of `text`, ignoring case: each character scores,
    /// more at the start of a word or right after the previous one, less after a gap or late in the text.
    static func fuzzy(_ needle: [Character], in text: String) -> (score: Int, positions: [Int])? {
        let haystack = text.map { $0.lowercased().first ?? $0 }
        guard let first = needle.first, needle.count <= haystack.count else { return nil }
        var best: (score: Int, positions: [Int])?
        for start in haystack.indices where haystack[start] == first {
            var positions = [start]
            var index = start + 1
            for character in needle.dropFirst() {
                while index < haystack.count, haystack[index] != character { index += 1 }
                guard index < haystack.count else { break }
                positions.append(index)
                index += 1
            }
            guard positions.count == needle.count else { break }
            let score = score(positions, in: haystack)
            if best.map({ score > $0.score }) ?? true { best = (score, positions) }
        }
        return best
    }

    private static func score(_ positions: [Int], in haystack: [Character]) -> Int {
        var score = -min(positions[0], 10)
        for (offset, position) in positions.enumerated() {
            score += 10
            if position == 0 || "/-_. ".contains(haystack[position - 1]) { score += 8 }
            guard offset > 0 else { continue }
            let gap = position - positions[offset - 1] - 1
            score += gap == 0 ? 6 : -(min(gap, 8) + 2)
        }
        return score
    }
}

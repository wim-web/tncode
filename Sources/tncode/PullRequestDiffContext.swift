import Foundation

enum PullRequestDiffContextError: LocalizedError {
    case incompletePatch, fileUnavailable, mismatchedFiles

    var errorDescription: String? {
        switch self {
        case .incompletePatch:
            String(localized: "Unchanged lines require a complete diff.")
        case .fileUnavailable:
            String(localized: "GitHub couldn’t supply both text versions of this file.")
        case .mismatchedFiles:
            String(localized: "The file contents don’t match the displayed diff.")
        }
    }
}

struct PullRequestDiffContext: Sendable {
    struct Gap: Sendable {
        let oldStart: Int
        let new: Range<Int>

        var old: Range<Int> { oldStart..<(oldStart + new.count) }

        func newNumber(for address: PullRequestDiff.LineAddress) -> Int? {
            switch address.side {
            case .left: old.contains(address.number) ? new.lowerBound + (address.number - oldStart) : nil
            case .right: new.contains(address.number) ? address.number : nil
            }
        }
    }

    enum Edge: Sendable { case start, end }

    enum Section: Identifiable {
        case hidden(Range<Int>)
        case lines(Range<Int>, [PullRequestDiff.Line])

        var id: Int {
            switch self {
            case .hidden(let range), .lines(let range, _): range.lowerBound
            }
        }
    }

    let gaps: [Int: Gap]
    private let newLines: [String]
    private var visible = IndexSet()

    init(diff: PullRequestDiff, oldText: String, newText: String) throws {
        let old = Self.fileLines(oldText)
        let new = Self.fileLines(newText)
        guard old.count <= 20_000, new.count <= 20_000 else { throw PullRequestDiffContextError.fileUnavailable }
        guard let gaps = diff.contextGaps(tail: (old.count + 1, new.count + 1)) else {
            throw PullRequestDiffContextError.mismatchedFiles
        }

        for hunk in diff.hunks {
            for line in hunk.lines {
                if let number = line.old, !Self.patchText(old[number - 1]).utf8.elementsEqual(line.text.utf8) {
                    throw PullRequestDiffContextError.mismatchedFiles
                }
                if let number = line.new, !Self.patchText(new[number - 1]).utf8.elementsEqual(line.text.utf8) {
                    throw PullRequestDiffContextError.mismatchedFiles
                }
            }
        }
        for gap in gaps.values {
            for (oldNumber, newNumber) in zip(gap.old, gap.new) {
                guard old[oldNumber - 1].utf8.elementsEqual(new[newNumber - 1].utf8) else {
                    throw PullRequestDiffContextError.mismatchedFiles
                }
            }
        }
        if gaps[diff.hunks.count] != nil, (oldText.utf8.last == 10) != (newText.utf8.last == 10) {
            throw PullRequestDiffContextError.mismatchedFiles
        }
        self.gaps = gaps
        newLines = new
    }

    mutating func expand(_ range: Range<Int>, from edge: Edge) {
        let count = min(20, range.count)
        switch edge {
        case .start: visible.insert(integersIn: range.lowerBound..<(range.lowerBound + count))
        case .end: visible.insert(integersIn: (range.upperBound - count)..<range.upperBound)
        }
    }

    mutating func reveal(_ addresses: [PullRequestDiff.LineAddress]) {
        for gap in gaps.values {
            for number in addresses.compactMap(gap.newNumber(for:)) {
                let start = max(gap.new.lowerBound, number - 5)
                let end = min(gap.new.upperBound, number + 6)
                visible.insert(integersIn: start..<end)
            }
        }
    }

    func sections(before hunkIndex: Int) -> [Section] {
        guard let gap = gaps[hunkIndex] else { return [] }
        var result: [Section] = []
        var start = gap.new.lowerBound
        for range in visible.rangeView(of: gap.new) {
            if start < range.lowerBound { result.append(.hidden(start..<range.lowerBound)) }
            result.append(.lines(range, lines(in: range, gap: gap)))
            start = range.upperBound
        }
        if start < gap.new.upperBound { result.append(.hidden(start..<gap.new.upperBound)) }
        return result
    }

    func selection(from first: PullRequestDiff.LineAddress,
                   to last: PullRequestDiff.LineAddress) -> PullRequestDiff.Selection? {
        guard first.side == last.side else { return nil }
        let start = first.number <= last.number ? first : last
        let end = first.number <= last.number ? last : first
        for gap in gaps.values {
            guard let first = gap.newNumber(for: start), let last = gap.newNumber(for: end),
                  visible.contains(integersIn: first..<(last + 1)) else { continue }
            return PullRequestDiff.Selection(start: start, end: end, lines: lines(in: first..<(last + 1), gap: gap))
        }
        return nil
    }

    private func lines(in range: Range<Int>, gap: Gap) -> [PullRequestDiff.Line] {
        range.map { number in
            PullRequestDiff.Line(id: -number, kind: .context, text: Self.patchText(newLines[number - 1]),
                                 old: gap.oldStart + (number - gap.new.lowerBound), new: number)
        }
    }

    private static func fileLines(_ text: String) -> [String] {
        var lines = text.utf8.split(separator: 10, omittingEmptySubsequences: false)
        if text.isEmpty || text.utf8.last == 10 { lines.removeLast() }
        return lines.map { String(decoding: $0, as: UTF8.self) }
    }

    private static func patchText(_ line: String) -> String {
        line.last == "\r" ? String(line.dropLast()) : line
    }
}

extension PullRequestDiff {
    func contextGaps(tail: (old: Int, new: Int)? = nil) -> [Int: PullRequestDiffContext.Gap]? {
        guard hasCompleteHunks else { return nil }
        var old = 1
        var new = 1
        var gaps: [Int: PullRequestDiffContext.Gap] = [:]
        let boundaries = hunks.map { ($0.old, $0.new) }
            + (tail.map { [($0.old..<$0.old, $0.new..<$0.new)] } ?? [])
        for (index, (oldRange, newRange)) in boundaries.enumerated() {
            let count = newRange.lowerBound - new
            guard count >= 0, oldRange.lowerBound - old == count else { return nil }
            if count > 0 {
                gaps[index] = PullRequestDiffContext.Gap(oldStart: old, new: new..<newRange.lowerBound)
            }
            old = oldRange.upperBound
            new = newRange.upperBound
        }
        return gaps
    }
}

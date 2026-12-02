import Foundation

struct PullRequestMarkdownTask {
    let marker: Range<Int>
    let isChecked: Bool

    init?(source: [UInt8], offset: Int) {
        guard offset >= 0, offset + 3 <= source.count, source[offset] == 91,
              source[offset + 2] == 93, [32, 88, 120].contains(source[offset + 1]),
              offset + 3 == source.count || [9, 10, 13, 32].contains(source[offset + 3]) else { return nil }
        let lineStart = source[..<offset].lastIndex(where: { $0 == 10 || $0 == 13 }).map { $0 + 1 } ?? 0
        let prefix = String(decoding: source[lineStart..<offset], as: UTF8.self)
        guard prefix.contains(#/(?:^|[> \t])(?:[-+*]|[0-9]{1,9}[.)])[ \t]+$/#) else { return nil }
        marker = offset..<(offset + 3)
        isChecked = source[offset + 1] != 32
    }

    func settingChecked(_ requested: Bool, in current: String, expected: String) -> String? {
        guard requested != isChecked, current.utf8.elementsEqual(expected.utf8) else { return nil }
        var bytes = Array(current.utf8)
        guard let task = Self(source: bytes, offset: marker.lowerBound), task.isChecked == isChecked else { return nil }
        bytes[marker.lowerBound + 1] = requested ? 120 : 32
        return String(decoding: bytes, as: UTF8.self)
    }
}

struct PullRequestMarkdownSource {
    private let lineStarts: [Int]
    private let byteCount: Int

    init(_ source: String) {
        var starts = [0]
        var previous: UInt8?
        var count = 0
        for byte in source.utf8 {
            count += 1
            if byte == 10 && previous == 13 {
                starts[starts.count - 1] = count
            } else if byte == 10 || byte == 13 {
                starts.append(count)
            }
            previous = byte
        }
        lineStarts = starts
        byteCount = count
    }

    func offset(line: Int, column: Int) -> Int? {
        guard lineStarts.indices.contains(line - 1), column > 0 else { return nil }
        let offset = lineStarts[line - 1] + column - 1
        let end = line < lineStarts.count ? lineStarts[line] : byteCount
        return offset < end ? offset : nil
    }
}

import Foundation

/// What a `sample` of the app says about its main thread, short enough for a line of the diagnostic log: the calls
/// most of its samples were under, and the app's own functions that were running. The log then names where the
/// main thread was even when none of the work the app counts ran (DiagnosticActivity), as when a framework keeps
/// laying views out without calling back into the app.
struct SampleSummary: Equatable {
    struct Function: Equatable {
        var name: String
        /// The samples it was in, wherever in the stack.
        var samples: Int
    }

    /// The samples taken of the main thread.
    var samples: Int
    /// The innermost calls that at least half of the samples were under, outermost first.
    var under: [String]
    /// The app's own functions, the most sampled first.
    var own: [Function]
    /// What else was in the most samples below `under`, where the stacks part ways: the frameworks' functions the
    /// main thread kept coming back to.
    var below: [Function]

    static let pathLength = 5
    static let ownLimit = 6
    static let belowLimit = 6
    static let nameLimit = 90
    /// What the compiler puts in most stacks for copying and comparing values: no one's work.
    private static let noise = ["main", "outlined ", "initializeWithCopy", "initializeWithTake", "assignWithCopy",
                                "assignWithTake", "destroy for ", "getEnumTag", "storeEnumTag", "__swift_", "DYLD-STUB$$",
                                "specialized Collection", "specialized Array", "specialized _Native",
                                "specialized Dictionary", "specialized Environment", "???", "<"]
    /// What stands between a framework's functions in every stack, and says nothing of which one it is.
    private static let frameworkNoise = ["AG::", "partial apply for ", "specialized implicit closure", "implicit closure",
                                         "specialized closure", "closure #", "protocol witness for ", "thunk for ",
                                         "@objc ", "withUnsafe"]

    /// Nil when the text has no call graph of a main thread.
    init?(sample text: String) {
        var process: Substring?
        var graph: [Node] = []
        var total: Int?
        var stack: [Int] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if total == nil {
                if process == nil, line.hasPrefix("Process:") {
                    process = line.dropFirst("Process:".count).split(separator: "[").first?
                        .trimmingCharacters(in: .whitespaces)[...]
                } else if line.contains("Thread_"), line.contains("com.apple.main-thread") {
                    total = Int(line.drop { $0 == " " }.prefix { $0.isNumber })
                }
                continue
            }
            // The next thread, or the end of the graph.
            guard let frame = Self.frame(line) else { break }
            while let last = stack.last, graph[last].depth >= frame.depth { stack.removeLast() }
            var node = frame
            node.parent = stack.last
            if let parent = stack.last { graph[parent].children.append(graph.count) }
            stack.append(graph.count)
            graph.append(node)
        }
        guard let total, total > 0, !graph.isEmpty else { return nil }
        samples = total

        // Down from the outermost call, always into the call with the most samples, while it has half of them.
        var path: [Int] = []
        var at: Int? = graph.indices.first { graph[$0].parent == nil }
        while let index = at, graph[index].samples * 2 >= total {
            path.append(index)
            at = graph[index].children.max { graph[$0].samples < graph[$1].samples }
        }
        under = path.suffix(Self.pathLength).map { Self.short(graph[$0].name) }

        // The samples each function was in. One that is in a stack twice, calling itself, is in that sample once.
        var names: [Substring: Int] = [:]
        var name: [Int] = []
        for node in graph {
            name.append(names[node.name] ?? names.count)
            names[node.name] = name[name.count - 1]
        }
        var counts = [Int](repeating: 0, count: names.count)
        var isOwn = [Bool](repeating: false, count: names.count)
        var isBelow = [Bool](repeating: false, count: names.count)
        let tip = path.last
        for index in graph.indices {
            var above = graph[index].parent
            var repeated = false
            var underTip = false
            while let parent = above {
                if name[parent] == name[index] { repeated = true }
                if parent == tip { underTip = true }
                above = graph[parent].parent
            }
            if !repeated { counts[name[index]] += graph[index].samples }
            if graph[index].binary == process { isOwn[name[index]] = true } else if underTip { isBelow[name[index]] = true }
        }
        func most(_ wanted: [Bool], _ limit: Int, without noise: [String] = Self.noise) -> [Function] {
            names.filter { wanted[$0.value] && !noise.contains(where: $0.key.hasPrefix) }
                .map { Function(name: Self.short($0.key), samples: counts[$0.value]) }
                .sorted { ($0.samples, $1.name) > ($1.samples, $0.name) }
                .prefix(limit).map { $0 }
        }
        own = most(isOwn, Self.ownLimit)
        below = most(isBelow, Self.belowLimit, without: Self.noise + Self.frameworkNoise)
    }

    /// The summary as the log has it.
    var line: String {
        var text = "The main thread's call stacks, from \(samples) samples: "
        text += under.isEmpty ? "no call had half of them." : "mostly under " + under.joined(separator: " > ") + "."
        func list(_ functions: [Function]) -> String {
            functions.map { "\($0.name) in \($0.samples)" }.joined(separator: ", ") + "."
        }
        if !below.isEmpty { text += " Below that, most often: " + list(below) }
        return text + (own.isEmpty ? " None of the app's own functions were in them."
            : " The app's own functions in them: " + list(own))
    }

    private struct Node {
        var depth: Int
        var samples: Int
        var name: Substring
        var binary: Substring?
        var parent: Int?
        var children: [Int] = []
    }

    /// One line of the call graph: `    +   3877 main  (in tncode) + 64  [0x103a0f010]`.
    private static func frame(_ line: Substring) -> Node? {
        let marks: Set<Character> = [" ", "+", "!", ":", "|"]
        let rest = line.drop { marks.contains($0) }
        let digits = rest.prefix { $0.isNumber }
        guard !digits.isEmpty, let samples = Int(digits) else { return nil }
        let call = rest.dropFirst(digits.count).drop { $0 == " " }
        guard !call.hasPrefix("Thread_") else { return nil }
        let depth = line.distance(from: line.startIndex, to: rest.startIndex)
        guard let binary = call.range(of: "  (in ") else {
            return Node(depth: depth, samples: samples, name: call.prefix { $0 != "[" }, binary: nil)
        }
        return Node(depth: depth, samples: samples, name: call[..<binary.lowerBound],
                    binary: call[binary.upperBound...].prefix { $0 != ")" })
    }

    private static func short(_ name: Substring) -> String {
        name.count > nameLimit ? name.prefix(nameLimit) + "…" : String(name)
    }
}

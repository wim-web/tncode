import Foundation

enum PullRequestFileTree {
    struct Row: Identifiable {
        enum Kind { case folder(expanded: Bool), file }

        let path: String
        let depth: Int
        let kind: Kind

        var id: String {
            switch kind {
            case .folder: "folder:\(path)"
            case .file: "file:\(path)"
            }
        }

        var name: String { String(path.split(separator: "/").last ?? Substring(path)) }
    }

    static func parents(of path: String) -> [String] {
        var folders: [String] = []
        var folder = ""
        for component in path.split(separator: "/").dropLast() {
            folder = folder.isEmpty ? String(component) : "\(folder)/\(component)"
            folders.append(folder)
        }
        return folders
    }

    static func folders(for paths: [String]) -> [String] {
        Array(Set(paths.flatMap(parents(of:))))
    }

    static func rows(for paths: [String], collapsed: Set<String>) -> [Row] {
        var tree: [String: [Row]] = [:]
        var seen = Set<String>()
        for path in paths {
            var parent = ""
            let folders = parents(of: path)
            for (depth, folder) in folders.enumerated() {
                if seen.insert(folder).inserted {
                    tree[parent, default: []].append(
                        Row(path: folder, depth: depth, kind: .folder(expanded: !collapsed.contains(folder)))
                    )
                }
                parent = folder
            }
            tree[parent, default: []].append(Row(path: path, depth: folders.count, kind: .file))
        }
        var output: [Row] = []
        func collect(_ parent: String) {
            for row in tree[parent, default: []] {
                output.append(row)
                if case .folder(true) = row.kind { collect(row.path) }
            }
        }
        collect("")
        return output
    }

    static func isTest(_ path: String) -> Bool {
        let folders: Set<String> = [
            "__tests__", "__mocks__", "__fixtures__", "__snapshots__", "test", "tests", "testing",
            "spec", "specs", "e2e", "evals", "mocks", "fixtures", "stubs", "testdata",
        ]
        let parts = path.split(separator: "/")
        if parts.dropLast().contains(where: { folders.contains($0.lowercased()) }) { return true }
        guard let name = parts.last else { return false }
        return name.contains(#/(?i)(?:\.(?:test|spec|e2e|eval|stories|mocks?|fixtures?|stubs?|fakes?)\.[^.]+$|_(?:test|spec)\.[^.]+$|^test_.+\.py$|\.snap$)/#)
            || name.contains(#/(?:Tests?|Spec)\.(?:java|kt|kts|scala|go|py|swift|m)$/#)
    }
}

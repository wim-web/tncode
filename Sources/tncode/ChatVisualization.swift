import SwiftUI

struct ChatVisualization: Decodable, Equatable, Sendable {
    static let prefix = "visualize"

    let path: String
    let title: String?

    init?(line: Substring) {
        guard line.hasPrefix(Self.prefix) else { return nil }
        guard let end = line.lastIndex(where: { $0 != " " && $0 != "\t" }), line[end] == "",
              let reference = try? JSONDecoder().decode(Self.self, from: Data(line[..<end].dropFirst(Self.prefix.count).utf8)),
              !reference.path.isEmpty, !reference.path.contains(where: \.isNewline),
              reference.title?.contains(where: \.isNewline) != true else { return nil }
        self = reference
    }

    static func references(in text: String) -> [(line: Int, reference: Self)] {
        guard text.contains(prefix) else { return [] }
        return TranscriptText.directiveLines(in: text).compactMap { index, line in
            Self(line: line).map { (index, $0) }
        }
    }

    var label: String {
        if let title, !title.isEmpty { return title }
        return (path as NSString).lastPathComponent
    }

    func html(in directory: String?) throws -> String {
        guard let directory, directory.hasPrefix("/"),
              ["html", "htm"].contains((path as NSString).pathExtension.lowercased()) else {
            throw WorkspaceFileError.unsupportedPath
        }
        let relative: String
        if path.hasPrefix("/") {
            let prefix = directory.hasSuffix("/") ? directory : directory + "/"
            guard path.hasPrefix(prefix) else { throw WorkspaceFileError.unsupportedPath }
            relative = String(path.dropFirst(prefix.count))
        } else {
            relative = path
        }
        let files = WorkspaceFiles(directory: directory)
        var budget = WorkspaceFiles.textLimit
        switch try files.searchText(relative, checkout: files.directoryIdentity(), budget: &budget) {
        case .text(let html): return html
        case .skipped, .tooLarge: throw WorkspaceFileError.unsupportedPath
        }
    }
}

private struct ChatVisualizationDirectoryKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var chatVisualizationDirectory: String? {
        get { self[ChatVisualizationDirectoryKey.self] }
        set { self[ChatVisualizationDirectoryKey.self] = newValue }
    }
}

struct ChatVisualizationPreview: View {
    let reference: ChatVisualization
    @Environment(\.chatVisualizationDirectory) private var directory

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ChatVisualizationPreview.body")
        Content(reference: reference, directory: directory)
            .id([directory, reference.path])
    }

    private struct Content: View {
        let reference: ChatVisualization
        let directory: String?
        enum LoadState { case loading, ready(String), unavailable }
        @State private var state = LoadState.loading

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Content.body")
            Group {
                switch state {
                case .ready(let html): ChatVisualizationWebView(html: html)
                case .unavailable:
                    Text("Unable to load this HTML preview.")
                        .t3Font(size: 12)
                case .loading:
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .frame(height: ChatVisualizationWebView.initialHeight)
                }
            }
            .task {
                do {
                    let html = try await loadWorkspaceFiles { try reference.html(in: directory) }
                    try Task.checkCancellation()
                    state = .ready(html)
                } catch {
                    if !Task.isCancelled { state = .unavailable }
                }
            }
        }
    }
}

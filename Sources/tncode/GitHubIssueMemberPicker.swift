import SwiftUI

struct GitHubIssueMemberPicker: View {
    let collection: GitHubIssueCollection
    let current: GitHubIssueMembers
    let reader: GitHubReader
    let repository: GitHubRepository
    let change: (GitHubIssueMember, Bool) -> Void

    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var options: [GitHubIssueMember] = []
    @State private var cursor: String?
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        let _ = DiagnosticActivity.shared.count("GitHubIssueMemberPicker.body")
        VStack(alignment: .leading, spacing: 8) {
            TextField(collection == .labels ? "Search labels" : "Search assignees", text: $query)
                .textFieldStyle(T3TextFieldStyle())
                .focused($focused)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(candidates) { member in
                        let selected = current.nodes.contains { $0.id == member.id }
                        Button { change(member, !selected) } label: {
                            HStack {
                                Text(verbatim: collection == .labels ? member.name : "@\(member.name)")
                                Spacer()
                                if selected { LucideIcon(.check, size: 14) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(T3MenuRowStyle())
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }
            if loading { ProgressView().controlSize(.small) }
            if let error { Text(error).foregroundStyle(.red) }
            if let cursor, !loading {
                Button("Load more") {
                    let text = query
                    Task { await load(text, after: cursor) }
                }
            } else if candidates.isEmpty && !loading && error == nil {
                Text("No matches").foregroundStyle(.secondary)
            }
        }
        .t3Font(.callout)
        .padding(12)
        .frame(width: 280, height: 270, alignment: .topLeading)
        .submitScope()
        .defaultFocus($focused, true)
        .task(id: query) { await load(query) }
    }

    private var candidates: [GitHubIssueMember] {
        let selected = current.nodes.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        var seen = Set<String>()
        return (selected + options).filter { seen.insert($0.id).inserted }
    }

    private func load(_ text: String, after cursor: String? = nil) async {
        loading = true
        error = nil
        if cursor == nil { options = []; self.cursor = nil }
        defer { if !Task.isCancelled && query == text { loading = false } }
        do {
            let page = try await reader.issueMembers(collection, matching: text, in: repository, after: cursor)
            guard !Task.isCancelled, query == text else { return }
            options += page.nodes
            self.cursor = page.pageInfo.hasNextPage ? page.pageInfo.endCursor : nil
        } catch {
            guard !Task.isCancelled, query == text else { return }
            self.error = error.localizedDescription
        }
    }
}

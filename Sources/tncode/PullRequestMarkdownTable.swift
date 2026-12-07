import SwiftUI

struct PullRequestMarkdownTable: View {
    let columns: [PresentationIntent.TableColumn.Alignment]
    let rows: [PullRequestMarkdownBlock.TableRow]
    let palette: T3Palette
    let repository: GitHubRepository?
    let reader: GitHubReader?

    @Environment(\.t3Typography) private var typography
    @State private var viewportWidth: CGFloat = 0

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestMarkdownTable.body")
        VStack(alignment: .trailing, spacing: 2) {
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(rows.indices, id: \.self) { index in
                        let row = rows[index]
                        GridRow(alignment: .top) {
                            ForEach(columns.indices, id: \.self) { column in
                                cell(row, column: column)
                            }
                        }
                        Rectangle()
                            .fill(palette.border.opacity(0.75))
                            .frame(height: 1)
                            .gridCellUnsizedAxes(.horizontal)
                    }
                }
                .frame(width: max(viewportWidth, CGFloat(columns.count) * 84 * typography.scale))
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
            PullRequestMarkdownCopyButton(label: "Copy contents", palette: palette) {
                rows.map { row in
                    columns.indices.map { index in
                        row.cells[index].map { String($0.characters).split(whereSeparator: \.isNewline).joined(separator: " ") } ?? ""
                    }.joined(separator: "\t")
                }.joined(separator: "\n")
            }
        }
    }

    private func cell(_ row: PullRequestMarkdownBlock.TableRow, column: Int) -> some View {
        let _ = DiagnosticActivity.shared.count("PullRequestMarkdownTable.cell")
        let alignment: Alignment = switch columns[column] {
        case .left: .leading
        case .center: .center
        case .right: .trailing
        @unknown default: .leading
        }
        return PullRequestMarkdownInline(value: row.cells[column] ?? AttributedString(), repository: repository, reader: reader)
            .t3Font(size: T3Type.body, weight: row.isHeader ? .semibold : .regular)
            .multilineTextAlignment(alignment == .trailing ? .trailing : alignment == .center ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(row.isHeader ? .isHeader : [])
            .frame(maxWidth: .infinity, alignment: alignment)
            .padding(.leading, column == 0 ? 0 : 12 * typography.scale)
            .padding(.trailing, column == columns.count - 1 ? 0 : 12 * typography.scale)
            .padding(.vertical, (row.isHeader ? 9 : 8) * typography.scale)
    }
}

import SwiftUI

struct TranscriptProgressDisclosure: ViewModifier {
    let id: String?
    @Binding var expanded: Set<String>

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("TranscriptProgressDisclosure.body")
        if let id {
            DisclosureGroup(isExpanded: Binding(get: { expanded.contains(id) }, set: { open in
                if open { expanded.insert(id) } else { expanded.remove(id) }
            })) {
                content
            } label: {
                Text("Progress updates")
                    .t3Font(size: 12)
                    .foregroundStyle(.secondary)
            }
        } else {
            content
        }
    }
}

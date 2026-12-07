import SwiftUI

/// Menu items SwiftUI builds when their menu opens. A `@ViewBuilder` closure handed straight to `.contextMenu` or
/// `Menu` runs on every evaluation of the view that holds it, while a view's body runs only when the menu needs it.
/// The items read the state of the moment the menu opens.
struct DeferredMenuContent<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        let _ = DiagnosticActivity.shared.count("DeferredMenuContent.body")
        content()
    }
}

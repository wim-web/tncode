import SwiftUI

/// Presents Settings the way T3 Code's route modal does: a card over the dimmed workspace in the same window,
/// instead of a macOS sheet.
struct SettingsPresentation: ViewModifier {
    @ObservedObject var model: WorkspaceModel
    let appearance: AppearanceSettings
    let browserDefaults: UserDefaults
    let pasteboard: NSPasteboard
    let openWelcome: () -> Void
    @State private var returnFocus = ReturnFocus()
    @State private var viewportSize = CGSize(width: 1080, height: 720)

    /// A sheet hands focus back to the main window when it closes; the in-window modal does the same.
    private final class ReturnFocus {
        weak var window: NSWindow?
        weak var responder: NSResponder?

        func capture() {
            guard let window = NSApp.keyWindow else { return }
            self.window = window
            if let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
               let field = editor.delegate as? NSResponder {
                responder = field
            } else {
                responder = window.firstResponder
            }
        }

        func restore() {
            defer { responder = nil }
            guard let window, let responder else { return }
            if let view = responder as? NSView, view.window !== window { return }
            window.makeFirstResponder(responder)
        }
    }

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("SettingsPresentation.body")
        content
            .blur(radius: model.settingsRequest == nil ? 0 : 2)
            .onChange(of: model.settingsRequest?.id) { previous, current in
                if previous == nil, current != nil { returnFocus.capture() }
                if previous != nil, current == nil {
                    Task { @MainActor in
                        await Task.yield()
                        if model.settingsRequest == nil, !model.showingWelcome { returnFocus.restore() }
                    }
                }
            }
            .overlay {
                if let request = model.settingsRequest {
                    let radius = T3RouteModalLayout.frame(in: viewportSize).radius
                    T3RouteModalContainer {
                        T3ModalBackdrop { request.requestClose() }
                        SettingsView(model: model, appearance: appearance, browserDefaults: browserDefaults,
                                     request: request, pasteboard: pasteboard, openWelcome: openWelcome)
                            .defaultAppStorage(browserDefaults)
                            .environment(\.settingsViewportHeight, viewportSize.height)
                            .modifier(T3ModalCard(radius: radius))
                    }
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { viewportSize = $0 }
                    .ignoresSafeArea()
                    .id(request.id)
                    .transition(.opacity.combined(with: .scale(scale: 0.985)))
                }
            }
            .animation(.easeOut(duration: 0.15), value: model.settingsRequest?.id)
            // Selects, menus and popovers of the workspace and of Settings float over both.
            .t3PopupHost()
            .environment(\.keybindings, model.keybindings.config)
    }
}

/// AppRouteModal sizing: inset 40 on windows at least 1024 wide, 24 from 640, edge to edge below; max 1280×960.
enum T3RouteModalLayout {
    struct Frame {
        let minX: CGFloat
        let minY: CGFloat
        let width: CGFloat
        let height: CGFloat
        let radius: CGFloat
    }

    static func frame(in size: CGSize) -> Frame {
        let inset: CGFloat = size.width >= 1024 ? 40 : size.width >= 640 ? 24 : 0
        let top = inset == 0 ? 0 : max(inset, inset == 24 ? WorkspaceLayout.headerHeight : 0)
        let width = min(1280, max(0, size.width - inset * 2))
        let height = min(960, max(0, size.height - top - inset))
        return Frame(minX: (size.width - width) / 2, minY: top + (size.height - top - inset - height) / 2,
                     width: width, height: height, radius: inset == 0 ? 0 : 16)
    }
}

/// Window-wide layer behind a modal: black 64% (dark) or canvas 60% (light).
struct T3ModalBackdrop: View {
    let dismiss: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3ModalBackdrop.body")
        T3Palette(colorScheme, t3Themes).backdrop
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture { dismiss?() }
            .accessibilityHidden(true)
    }
}

/// Places the modal backdrop and card at exact window bounds without querying SettingsView's size during scrolls.
private struct T3RouteModalContainer: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        DiagnosticActivity.shared.count("T3RouteModalContainer.sizeThatFits")
        return proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        DiagnosticActivity.shared.count("T3RouteModalContainer.placeSubviews")
        guard subviews.count >= 2 else { return }
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        let frame = T3RouteModalLayout.frame(in: bounds.size)
        subviews[1].place(
            at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: frame.width, height: frame.height)
        )
    }
}

/// Canvas-coloured card with T3 Code's modal radius, hairline border and shadow.
struct T3ModalCard: ViewModifier {
    var radius: CGFloat = 16
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("T3ModalCard.body")
        let palette = T3Palette(colorScheme, t3Themes)
        content
            .clipShape(RoundedRectangle(cornerRadius: radius))
            .overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(palette.border) }
            .background {
                RoundedRectangle(cornerRadius: radius)
                    .fill(palette.canvas)
                    .shadow(color: .black.opacity(0.35), radius: 20, y: 25)
            }
    }
}

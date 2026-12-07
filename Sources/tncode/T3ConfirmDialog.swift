import Carbon
import SwiftUI

// In-window dialogs drawn like T3 Code's ui/dialog.tsx and ui/alert-dialog.tsx: a card over the dimmed window
// instead of a macOS sheet or alert.
//
//     .t3ConfirmDialog(item: $archiveConfirmation,
//                      title: { String(localized: "Archive thread \"\($0.title)\"?") },
//                      identifier: { _ in "archive-thread" }) { request in archive(request) }
//
//     .t3Dialog(item: $customSnooze, width: 448, onDismiss: openOptionsIfAsked) { request in
//         CustomSnoozeView(...)
//     }

extension View {
    /// T3 Code's confirm dialog (ConfirmDialogHost.tsx): a 512pt card with the title (20pt semibold), an optional
    /// description (14pt muted) and a footer band with [Cancel] [Confirm].
    ///
    /// - Parameters:
    ///   - item: The dialog shows while this is non-nil. Cancel, Escape, Confirm and Return set it back to nil.
    ///   - title: Shown as given, so pass localized text (`String(localized:)`).
    ///   - message: Optional description under the title, shown as given.
    ///   - confirmTitle: Localization key of the confirm button; T3 Code always says "Confirm".
    ///   - destructive: Draws the confirm button in the destructive colour instead of the primary one.
    ///   - identifier: Names the buttons `cancel-<identifier>` and `confirm-<identifier>` and the card
    ///     `<identifier>-dialog`; without it they are `cancel-confirm-dialog`, `confirm-confirm-dialog`, `confirm-dialog`.
    ///   - onDismiss: Runs whenever the dialog goes away, after `confirm` when it was confirmed.
    ///   - confirm: Runs with the shown item after `item` is cleared.
    func t3ConfirmDialog<Item>(item: Binding<Item?>,
                               title: @escaping (Item) -> String,
                               message: @escaping (Item) -> String? = { _ in nil },
                               confirmTitle: String = "Confirm",
                               destructive: Bool = false,
                               identifier: ((Item) -> String)? = nil,
                               onDismiss: (() -> Void)? = nil,
                               confirm: @escaping (Item) -> Void) -> some View {
        let _ = DiagnosticActivity.shared.count("View.t3ConfirmDialog")
        return t3Dialog(item: item, width: 512, dismissesOnBackdrop: false, onDismiss: onDismiss) { current in
            T3ConfirmDialogCard(title: title(current), message: message(current), confirmTitle: confirmTitle,
                                destructive: destructive, identifier: identifier?(current),
                                cancel: { item.wrappedValue = nil },
                                confirm: {
                                    item.wrappedValue = nil
                                    confirm(current)
                                })
        }
    }

    /// Presents `content` as a T3 Code dialog in this window: a dimmed, blurred backdrop and a centered glass card
    /// (radius 16, hairline border) at most `width` wide. Escape clears `item`; so does a click on the backdrop
    /// when `dismissesOnBackdrop` is true. `onDismiss` runs when `item` becomes nil for any reason, like a sheet's.
    /// Focus returns to what had it before, unless the dismissal moved it elsewhere.
    func t3Dialog<Item, Card: View>(item: Binding<Item?>, width: CGFloat = 512, dismissesOnBackdrop: Bool = true,
                                    onDismiss: (() -> Void)? = nil,
                                    @ViewBuilder content: @escaping (Item) -> Card) -> some View {
        let _ = DiagnosticActivity.shared.count("View.t3Dialog")
        return modifier(T3DialogPresenter(item: item, width: width, dismissesOnBackdrop: dismissesOnBackdrop,
                                   onDismiss: onDismiss, card: content))
    }
}

/// The alert card itself, for hosts that place it themselves.
struct T3ConfirmDialogCard: View {
    let title: String
    let message: String?
    var confirmTitle = "Confirm"
    var destructive = false
    var identifier: String?
    let cancel: () -> Void
    let confirm: () -> Void
    @FocusState private var confirmFocused: Bool

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3ConfirmDialogCard.body")
        let name = identifier ?? "confirm-dialog"
        VStack(alignment: .leading, spacing: 0) {
            T3DialogHeader(title: title, description: message)
            T3DialogFooter {
                Button(action: cancel) { Text("Cancel") }
                    .buttonStyle(T3DialogButtonStyle(kind: .outline))
                    .accessibilityIdentifier("cancel-\(name)")
                Button(action: confirm) { Text(localized: confirmTitle) }
                    .buttonStyle(T3DialogButtonStyle(kind: destructive ? .destructive : .primary))
                    .focusable()
                    .focused($confirmFocused)
                    .focusVisibleRing()
                    .accessibilityIdentifier("confirm-\(name)")
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityIdentifier(identifier.map { "\($0)-dialog" } ?? "confirm-dialog")
        .background {
            // Return confirms wherever focus is in the window, as in T3 Code's alert.
            WindowKeyMonitor { event, window in
                guard window.attachedSheet == nil, NSApp.modalWindow == nil,
                      event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
                      (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true,
                      [kVK_Return, kVK_ANSI_KeypadEnter].contains(Int(event.keyCode)) else { return false }
                if !event.isARepeat { confirm() }
                return true
            }
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
        // Takes focus from the window behind so typing cannot reach the composer under the dialog.
        .task { confirmFocused = true }
    }
}

/// DialogHeader / AlertDialogHeader: padding 24, title 20pt semibold, description 14pt muted, 8pt apart.
struct T3DialogHeader: View {
    let title: String
    var description: String? = nil
    /// 12 when a panel follows (DialogHeader `pb-3`), 24 when the footer follows directly.
    var bottomPadding: CGFloat = 24
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3DialogHeader.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title)
                .t3Font(size: 20, weight: .semibold)
                .lineSpacing(3)
                .foregroundStyle(palette.foreground)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let description {
                Text(verbatim: description)
                    .t3Font(size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding([.horizontal, .top], 24)
        .padding(.bottom, bottomPadding)
    }
}

/// DialogFooter: a band with a top border on muted 72%, padding 16×24, buttons 8pt apart and right-aligned
/// unless the content puts a Spacer in.
struct T3DialogFooter<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3DialogFooter.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 8) { content() }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(palette.dialogFooterFill)
            .overlay(alignment: .top) { Rectangle().fill(palette.border).frame(height: 1) }
    }
}

/// ui/button.tsx at its default size (32pt, 14pt medium, radius 8): primary, destructive, outline or ghost-muted.
struct T3DialogButtonStyle: ButtonStyle {
    enum Kind { case primary, destructive, outline, ghostMuted }
    var kind: Kind = .primary
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("T3DialogButtonStyle.makeBody")
        Chrome(configuration: configuration, kind: kind, palette: T3Palette(colorScheme, t3Themes), isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let kind: Kind
        let palette: T3Palette
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            configuration.label
                .t3Font(size: 14, weight: .medium)
                .lineLimit(1)
                .foregroundStyle(foreground)
                .padding(.horizontal, 11)
                .frame(height: 32)
                .background(fill, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    switch kind {
                    case .primary, .destructive:
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(LinearGradient(colors: [.white.opacity(0.16), .clear],
                                                         startPoint: .top, endPoint: .init(x: 0.5, y: 0.1)))
                    case .outline:
                        RoundedRectangle(cornerRadius: 8).strokeBorder(palette.outlineBorder)
                    case .ghostMuted:
                        EmptyView()
                    }
                }
                .shadow(color: .black.opacity(kind == .outline && !palette.isDark ? 0.05 : 0), radius: 1, y: 1)
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .opacity(isEnabled ? 1 : 0.64)
                .onHover { hovering = $0 && isEnabled }
        }

        private var foreground: Color {
            switch kind {
            case .primary: palette.primaryForeground
            case .destructive: .white
            case .outline: palette.foreground
            case .ghostMuted: hovering ? palette.foreground : palette.mutedForeground
            }
        }

        private var fill: Color {
            switch kind {
            case .primary: palette.primary.opacity(hovering ? 0.9 : 1)
            case .destructive: palette.destructive.opacity(hovering ? 0.9 : 1)
            case .outline: hovering ? (palette.isDark ? Color.white.opacity(0.07) : Color(hex: 0xF4F4F5, opacity: 0.5))
                                    : palette.outlineFill
            case .ghostMuted: hovering || configuration.isPressed ? palette.accentFill : .clear
            }
        }
    }
}

/// `dialog-glass`: the canvas at 80% over a blur, radius 16, a 10% (8% dark) hairline and a deep soft shadow.
struct T3DialogSurface: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("T3DialogSurface.body")
        let palette = T3Palette(colorScheme, t3Themes)
        content
            .background(palette.dialogGlass)
            .background(.ultraThinMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(palette.dialogBorder).allowsHitTesting(false) }
            .shadow(color: .black.opacity(0.3), radius: 22, y: 22)
    }
}

private struct T3DialogPresenter<Item, Card: View>: ViewModifier {
    @Binding var item: Item?
    let width: CGFloat
    let dismissesOnBackdrop: Bool
    let onDismiss: (() -> Void)?
    let card: (Item) -> Card
    @State private var returnFocus = T3DialogReturnFocus()

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("T3DialogPresenter.body")
        let presented = item != nil
        content
            .blur(radius: presented ? 2 : 0)
            .onChange(of: presented) { _, presented in
                if presented {
                    returnFocus.capture()
                } else {
                    onDismiss?()
                    returnFocus.restore()
                }
            }
            .overlay {
                // The animation stays inside the overlay so a confirmed action's own changes are not animated.
                ZStack {
                    if let current = item {
                        T3ModalBackdrop(dismiss: dismissesOnBackdrop ? { item = nil } : nil)
                            .transition(.opacity)
                        card(current)
                            .frame(maxWidth: width)
                            .modifier(T3DialogSurface())
                            .accessibilityAddTraits(.isModal)
                            .padding(16)
                            .background {
                                WindowKeyMonitor { event, window in
                                    guard Int(event.keyCode) == kVK_Escape, window.attachedSheet == nil,
                                          NSApp.modalWindow == nil,
                                          event.modifierFlags.intersection([.command, .shift, .option, .control]).isEmpty,
                                          (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true
                                    else { return false }
                                    if !event.isARepeat { item = nil }
                                    return true
                                }
                                .frame(width: 0, height: 0)
                                .accessibilityHidden(true)
                            }
                            .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    }
                }
                .ignoresSafeArea()
                .animation(.easeOut(duration: 0.15), value: presented)
            }
    }
}

/// A sheet hands focus back to the window when it closes; the in-window dialog does the same.
@MainActor
private final class T3DialogReturnFocus {
    private weak var window: NSWindow?
    private weak var responder: NSResponder?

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
        Task { @MainActor in
            await Task.yield()
            defer { responder = nil }
            // A confirmed action may have focused a field itself; leave that alone.
            guard let window, let responder, window.firstResponder !== responder,
                  !(window.firstResponder is NSTextView) else { return }
            if let view = responder as? NSView, view.window !== window { return }
            window.makeFirstResponder(responder)
        }
    }
}

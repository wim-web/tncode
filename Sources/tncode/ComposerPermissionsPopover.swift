import SwiftUI

/// The context strip's permissions menu (T3 Code's ComposerPermissionsSection): the modes as one segmented
/// row of icons, with the shown mode's name and description below. Hovering a segment previews its mode.
struct ComposerPermissionsPopover: View {
    let selection: ToolPermission
    /// The modes the thread's provider offers (T3 Code's `supportedRuntimeModes`).
    var modes: [ToolPermission] = ToolPermission.allCases
    let choose: (ToolPermission) -> Void
    @State private var preview: ToolPermission?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ComposerPermissionsPopover.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let shown = preview ?? selection
        VStack(alignment: .leading, spacing: 6) {
            Text("Permissions")
                .t3Font(size: 12, weight: .medium)
                .foregroundStyle(palette.mutedForeground)
            HStack(spacing: 0) {
                ForEach(Array(modes.enumerated()), id: \.element) { index, permission in
                    segment(permission, first: index == 0, last: index == modes.count - 1,
                            palette: palette)
                }
            }
            .padding(2)
            .background(palette.input.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Permissions")
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: shown.title)
                    .t3Font(size: 14)
                    .foregroundStyle(shown == selection ? palette.foreground : palette.mutedForeground)
                // Two lines reserved so the popover does not shift while modes are previewed.
                Text(verbatim: shown.summary)
                    .t3Font(size: 12)
                    .lineSpacing(16 - 14.3)
                    .foregroundStyle(palette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .topLeading)
            }
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: 288)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tool-permissions-popover")
    }

    private func segment(_ permission: ToolPermission, first: Bool, last: Bool, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("ComposerPermissionsPopover.segment")
        let checked = permission == selection
        let shape = UnevenRoundedRectangle(topLeadingRadius: first ? 6 : 0, bottomLeadingRadius: first ? 6 : 0,
                                           bottomTrailingRadius: last ? 6 : 0, topTrailingRadius: last ? 6 : 0)
        return Button {
            if !checked { choose(permission) }
        } label: {
            LucideIcon(permission.t3Glyph, size: 14)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .contentShape(shape)
        }
        .buttonStyle(Segment(checked: checked, shape: shape, palette: palette))
        .onHover { hovering in
            if hovering { preview = permission } else if preview == permission { preview = nil }
        }
        .accessibilityLabel(Text(verbatim: permission.title))
        .accessibilityHint(Text(verbatim: permission.summary))
        .accessibilityAddTraits(checked ? .isSelected : [])
        .accessibilityIdentifier("tool-mode-\(permission.rawValue)")
    }

    private struct Segment: ButtonStyle {
        let checked: Bool
        let shape: UnevenRoundedRectangle
        let palette: T3Palette

        func makeBody(configuration: Configuration) -> some View {
            let _ = DiagnosticActivity.shared.count("Segment.makeBody")
            Chrome(configuration: configuration, checked: checked, shape: shape, palette: palette)
        }

        private struct Chrome: View {
            let configuration: ButtonStyleConfiguration
            let checked: Bool
            let shape: UnevenRoundedRectangle
            let palette: T3Palette
            @State private var hovering = false

            var body: some View {
                let _ = DiagnosticActivity.shared.count("Chrome.body")
                configuration.label
                    .foregroundStyle(checked || hovering ? palette.foreground : palette.mutedForeground)
                    .background(checked ? palette.input.opacity(0.72) : hovering ? palette.accentFill : .clear, in: shape)
                    .onHover { hovering = $0 }
            }
        }
    }
}

extension ToolPermission {
    /// The mode's icon as T3 Code draws it (runtimeModeConfig).
    var t3Glyph: LucideGlyph {
        switch self {
        case .supervised: .lock
        case .autoAcceptEdits: .penLine
        case .auto: .shieldCheck
        case .fullAccess: .shieldOff
        }
    }
}

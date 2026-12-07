import SwiftUI

struct SidebarScopeIcon<Icon: View>: View {
    let selected: Bool
    @ViewBuilder let icon: () -> Icon
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarScopeIcon.body")
        let palette = T3Palette(colorScheme, t3Themes)
        icon()
            .frame(width: 16, height: 16)
            .overlay(alignment: .bottomTrailing) {
                if selected {
                    Image(systemName: "checkmark")
                        .t3Font(size: 8, weight: .heavy)
                        .foregroundStyle(palette.primaryForeground)
                        .frame(width: 12, height: 12)
                        .background(palette.primary, in: Circle())
                        .background(Circle().inset(by: -2).fill(palette.popover))
                        .offset(x: 4, y: 4)
                }
            }
            .accessibilityHidden(true)
    }
}

struct SidebarProjectScopeRow: View {
    let project: Project
    let setIncluded: (Bool) -> Void
    let selectOnly: () -> Void
    let togglePin: () -> Void
    var highlighted = false
    var openSettings: (() -> Void)? = nil

    private var included: Bool { project.inSidebarScope == true }
    private var pinned: Bool { project.pinned == true }
    private var pinLabel: String {
        pinned ? String(localized: "Unpin \(project.displayTitle)") : String(localized: "Pin \(project.displayTitle)")
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarProjectScopeRow.body")
        ZStack(alignment: .trailing) {
            Button {
                if let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseUp].contains(event.type),
                   event.modifierFlags.contains(.shift) {
                    setIncluded(!included)
                } else {
                    selectOnly()
                }
            } label: {
                HStack(spacing: 8) {
                    SidebarScopeIcon(selected: included) {
                        ProjectIconView(icon: project.icon, fallback: "bubble.left",
                                        projectName: project.isScratch ? nil : project.title)
                    }
                    Text(verbatim: project.displayTitle).t3Font(size: 14)
                }
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.trailing, openSettings == nil ? 24 : 48)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .overlay {
                // T3 Code opens Project settings when a project row is right-clicked.
                if let openSettings { RightClickAction(action: openSettings) }
            }
            .accessibilityIdentifier("project-filter-choice-\(project.id)")
            .accessibilityAddTraits(included ? .isSelected : [])
            HStack(spacing: 0) {
                if let openSettings, highlighted {
                    Button(action: openSettings) { Image(systemName: "gearshape").t3Font(size: 14) }
                        .buttonStyle(T3IconButtonStyle(size: 24))
                        .help("Project settings for \(project.title)")
                        .accessibilityLabel("Project settings for \(project.title)")
                        .accessibilityIdentifier("project-filter-settings-\(project.id)")
                }
                if highlighted || pinned {
                    ProjectPinButton(pinned: pinned, label: pinLabel, action: togglePin)
                        .accessibilityIdentifier("project-filter-pin-\(project.id)")
                }
            }
            .padding(.trailing, 8)
        }
    }
}

/// ProjectPinButton: an outline pin that turns into PinOff while hovered when the project is pinned.
private struct ProjectPinButton: View {
    let pinned: Bool
    let label: String
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.keybindings) private var keybindings

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ProjectPinButton.body")
        Button(action: action) {
            LucideIcon(pinned && hovering ? .pinOff : .pin, size: 14)
        }
        .buttonStyle(T3IconButtonStyle(size: 24))
        .onHover { hovering = $0 }
        .help(keybindings.hint(label, for: .threadPin, in: CommandPaletteSession.Key.keybindingContext))
        .accessibilityLabel(label)
    }
}

/// Runs an action on a right-click (or Control-click) without taking ordinary clicks from the view beneath.
struct RightClickAction: NSViewRepresentable {
    let action: () -> Void

    final class Catcher: NSView {
        var action: (() -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent else { return nil }
            let secondary = event.type == .rightMouseDown
                || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            return secondary ? super.hitTest(point) : nil
        }

        override func rightMouseDown(with event: NSEvent) { action?() }
        override func mouseDown(with event: NSEvent) { action?() }
    }

    func makeNSView(context: Context) -> Catcher {
        DiagnosticActivity.shared.count("RightClickAction.makeNSView")
        let view = Catcher()
        view.action = action
        return view
    }

    func updateNSView(_ view: Catcher, context: Context) {
        DiagnosticActivity.shared.count("RightClickAction.updateNSView")
        view.action = action
    }
}

import AppKit
import SwiftUI

// Building blocks for T3 Code's settings pages (components/settings/*, ui/switch.tsx, ui/select.tsx, ui/input.tsx).

/// Section heading (16/600) above a rounded group card. Put `SettingsDivider()` between rows.
/// `titleAction` sits right after the title; `trailing` is the header action at the far end.
struct SettingsSection<Content: View, Trailing: View, Icon: View, TitleAction: View>: View {
    var title: String?
    var plain = false
    @ViewBuilder let content: Content
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let icon: Icon
    @ViewBuilder let titleAction: TitleAction
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.settingsFlatGroups) private var flat

    init(_ title: String? = nil, plain: Bool = false,
         @ViewBuilder content: () -> Content, @ViewBuilder trailing: () -> Trailing = { EmptyView() },
         @ViewBuilder icon: () -> Icon = { EmptyView() }, @ViewBuilder titleAction: () -> TitleAction = { EmptyView() }) {
        self.title = title
        self.plain = plain
        self.content = content()
        self.trailing = trailing()
        self.icon = icon()
        self.titleAction = titleAction()
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SettingsSection.body")
        let palette = T3Palette(colorScheme, t3Themes)
        SettingsColumnLayout(spacing: 10) {
            if let title {
                HStack(spacing: 16) {
                    HStack(spacing: 4) {
                        HStack(spacing: 8) {
                            icon
                            Text(localized: title)
                                .t3Font(size: 16, weight: .semibold)
                                .foregroundStyle(palette.foreground)
                                .lineLimit(1)
                                .accessibilityAddTraits(.isHeader)
                        }
                        .frame(minHeight: 28)
                        titleAction
                    }
                    Spacer(minLength: 0)
                    trailing.frame(minWidth: 28, minHeight: 28, alignment: .trailing)
                }
                .padding(.horizontal, 16)
                .frame(minHeight: 28)
            }
            if plain {
                SettingsColumnLayout(spacing: 4) { content }
            } else {
                SettingsColumnLayout(spacing: 0) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(1)
                    .background {
                        if !flat {
                            T3RoundedSurface(fill: palette.card.opacity(0.4), base: palette.canvas, radius: 12,
                                             shadowOpacity: palette.isDark ? 0 : 0.05)
                        }
                    }
                    .overlay {
                        if !flat { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border.opacity(0.6)) }
                    }
            }
        }
    }
}

/// Single-pass leading-aligned vertical column for scrollable Settings content.
/// Avoids `VStack`'s multi-pass `prioritize` and recursive `explicitAlignment` queries when nested.
struct SettingsColumnLayout: Layout {
    var spacing: CGFloat = 0

    struct Cache {
        var measured = false
        var width: CGFloat?
        var sizes: [CGSize] = []
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.measured = false
        cache.sizes.removeAll(keepingCapacity: true)
    }

    private func measure(width: CGFloat?, subviews: Subviews, cache: inout Cache) -> [CGSize] {
        if cache.measured, cache.width == width, cache.sizes.count == subviews.count {
            return cache.sizes
        }
        let proposal = ProposedViewSize(width: width, height: nil)
        var sizes: [CGSize] = []
        sizes.reserveCapacity(subviews.count)
        for subview in subviews {
            sizes.append(subview.sizeThatFits(proposal))
        }
        cache.measured = true
        cache.width = width
        cache.sizes = sizes
        return sizes
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        DiagnosticActivity.shared.count("SettingsColumnLayout.sizeThatFits")
        let sizes = measure(width: proposal.width, subviews: subviews, cache: &cache)
        var width: CGFloat = 0
        var height: CGFloat = 0
        for (index, size) in sizes.enumerated() {
            if size.width > width { width = size.width }
            height += size.height
            if index > 0 { height += spacing }
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        DiagnosticActivity.shared.count("SettingsColumnLayout.placeSubviews")
        let sizes = measure(width: bounds.width, subviews: subviews, cache: &cache)
        let childProposal = ProposedViewSize(width: bounds.width, height: nil)
        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            subview.place(at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading, proposal: childProposal)
            y += sizes[index].height
            if index + 1 < subviews.count { y += spacing }
        }
    }
}

/// Rounded surface whose drop shadow stays on its own shape layer instead of propagating to child layers.
struct T3RoundedSurface: View {
    let fill: Color
    var base: Color? = nil
    var radius: CGFloat = 8
    var shadowOpacity: Double = 0

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3RoundedSurface.body")
        if shadowOpacity > 0 {
            RoundedRectangle(cornerRadius: radius)
                .fill(base ?? fill)
                .shadow(color: .black.opacity(shadowOpacity), radius: 1, y: 1)
                .overlay {
                    if base != nil {
                        RoundedRectangle(cornerRadius: radius).fill(fill)
                    }
                }
        } else {
            RoundedRectangle(cornerRadius: radius).fill(fill)
        }
    }
}

private struct OptionalDropShadow: ViewModifier {
    let opacity: Double

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("OptionalDropShadow.body")
        if opacity > 0 {
            content.shadow(color: .black.opacity(opacity), radius: 1, y: 1)
        } else {
            content
        }
    }
}

private struct SettingsFlatGroupsKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Sections in the provider detail pane sit flat in its card: no border, fill or shadow, dividers kept.
    var settingsFlatGroups: Bool {
        get { self[SettingsFlatGroupsKey.self] }
        set { self[SettingsFlatGroupsKey.self] = newValue }
    }
}

/// Hairline between rows inside a settings card.
struct SettingsDivider: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SettingsDivider.body")
        Rectangle().fill(T3Palette(colorScheme, t3Themes).border.opacity(0.5)).frame(height: 1)
    }
}

/// Title and description on the left, control on the right; optional full-width detail below.
struct SettingsRow<Control: View, Detail: View>: View {
    let title: String
    var description: String?
    var descriptionID: String?
    var status: String?
    var statusID: String?
    var reset: SettingsResetButton?
    /// A row nested inside another row's detail, without its own side padding (T3 Code's `px-0 py-2`).
    var nested = false
    @ViewBuilder let control: Control
    @ViewBuilder let detail: Detail
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    /// Below 512pt the control drops under the text, like T3 Code's `@min-[32rem]/settings-row` grid.
    @State private var stacked = false

    init(_ title: String, description: String? = nil, descriptionID: String? = nil, status: String? = nil,
         statusID: String? = nil, reset: SettingsResetButton? = nil, nested: Bool = false,
         @ViewBuilder control: () -> Control, @ViewBuilder detail: () -> Detail = { EmptyView() }) {
        self.title = title
        self.description = description
        self.descriptionID = descriptionID
        self.status = status
        self.statusID = statusID
        self.reset = reset
        self.nested = nested
        self.control = control()
        self.detail = detail()
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SettingsRow.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                             : AnyLayout(HStackLayout(alignment: .center, spacing: 32))
        VStack(alignment: .leading, spacing: 12) {
            layout {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(localized: title)
                            .t3Font(size: 14, weight: .medium)
                            .foregroundStyle(palette.foreground)
                        // The reset slot keeps its 20×20 space even when empty, as in T3 Code.
                        ZStack { if let reset { reset } }.frame(width: 20, height: 20)
                    }
                    .frame(minHeight: 20)
                    if let description {
                        Text(localized: description)
                            .t3Font(size: 12)
                            .lineSpacing(3)
                            .foregroundStyle(palette.mutedForeground)
                            .frame(maxWidth: 672, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier(descriptionID ?? "")
                            .modifier(SelectableWhenIdentified(identified: descriptionID != nil))
                    }
                    if let status {
                        Text(localized: status)
                            .t3Font(size: 12)
                            .foregroundStyle(palette.mutedForeground)
                            .padding(.top, 2)
                            .accessibilityIdentifier(statusID ?? "")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) { control }
                    .fixedSize(horizontal: !stacked, vertical: false)
            }
            detail
        }
        .padding(.horizontal, nested ? 0 : 16)
        .padding(.vertical, nested ? 8 : 12)
        .onGeometryChange(for: Bool.self) { $0.size.width < 512 } action: { stacked = $0 }
    }
}

/// 20×20 undo glyph shown next to a row title when the value differs from its default.
struct SettingsResetButton: View {
    let label: String
    let identifier: String
    let action: () -> Void

    init(_ label: String, id identifier: String, action: @escaping () -> Void) {
        self.label = label
        self.identifier = identifier
        self.action = action
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SettingsResetButton.body")
        Button(action: action) {
            Image(systemName: "arrow.uturn.backward").t3Font(size: 10, weight: .medium)
        }
        .buttonStyle(T3IconButtonStyle(size: 20))
        .help("Reset to default")
        .accessibilityLabel(Text(localized: label))
        .accessibilityIdentifier(identifier)
    }
}

/// Inline status or error line under a section, 12pt.
struct SettingsMessage: View {
    let text: String
    var isError = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(_ text: String, isError: Bool = true) {
        self.text = text
        self.isError = isError
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SettingsMessage.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Text(localized: text)
            .t3Font(size: 12)
            .foregroundStyle(isError ? palette.destructiveForeground : palette.mutedForeground)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Bordered field chrome shared by selects and inputs: 28pt (sm) or 32pt, radius 8.
struct T3FieldChrome: ViewModifier {
    var height: CGFloat = 28
    var focused = false
    /// A select whose popup is open drops its shadow (`[data-pressed]:shadow-none`).
    var pressed = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("T3FieldChrome.body")
        let palette = T3Palette(colorScheme, t3Themes)
        content
            .padding(.horizontal, height >= 32 ? 11 : 9)
            .frame(height: height)
            .background {
                T3RoundedSurface(fill: palette.fieldFill, radius: 8,
                                 shadowOpacity: pressed || focused || palette.isDark ? 0 : 0.05)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? palette.ring : palette.input)
                if focused {
                    RoundedRectangle(cornerRadius: 8).strokeBorder(palette.ring.opacity(0.24), lineWidth: 3).padding(1)
                }
            }
    }
}

/// T3 Code text input. Use `T3TextField` when the focus ring matters; this style keeps existing TextFields.
struct T3TextFieldStyle: TextFieldStyle {
    var height: CGFloat = 28

    // swiftlint:disable:next identifier_name
    func _body(configuration: TextField<Self._Label>) -> some View {
        let _ = DiagnosticActivity.shared.count("T3TextFieldStyle._body")
        configuration
            .textFieldStyle(.plain)
            .t3Font(size: 14)
            .modifier(T3FieldChrome(height: height))
    }
}

/// T3 Code's Select (ui/select.tsx): a bordered trigger (radius 8, 14pt value, 14pt chevron) that opens the
/// select popup. Size sm is 28pt tall, the default size 32pt.
/// Accessibility exposes a standard pop-up button so the value can be read and picked.
struct T3Select<Value: Hashable>: View {
    struct Option {
        let value: Value
        let label: String
    }

    let title: String
    @Binding var selection: Value
    let options: [Option]
    /// Nil fits the trigger to its value, like T3 Code's `w-auto` selects.
    var width: CGFloat? = 160
    /// With `width` nil, the least the trigger measures.
    var minWidth: CGFloat?
    /// The popup marks this option "(default)", as T3 Code's popups do; the trigger keeps the plain label.
    var defaultValue: Value?
    /// Which edge of the trigger the popup lines up with; T3 Code's settings rows use the trailing edge.
    var align = T3PopupPlacement.Align.end
    /// 28 (size sm) or 32 (default size).
    var height: CGFloat = 28
    /// The trigger fills the width it is given (`w-full`) and truncates its value.
    var expands = false
    /// Labels are shown as given instead of being looked up as localization keys (branch and table names).
    var verbatim = false
    /// The popup opens over the trigger with the chosen row on it (`SelectPopup`'s default), instead of below.
    var alignsItemWithTrigger = false
    /// False exposes the trigger as a button named `title` with the value, and the popup's rows as buttons,
    /// instead of a native pop-up button.
    var nativeAccessibility = true
    /// Accessibility identifier of each row in the popup.
    var optionIdentifier: ((Value) -> String)?
    @State private var open = false
    @State private var anchor = T3MenuAnchor()
    @Environment(\.t3PopupHosted) private var hosted

    init(_ title: String, selection: Binding<Value>, options: [(Value, String)], width: CGFloat? = 160,
         minWidth: CGFloat? = nil, defaultValue: Value? = nil, align: T3PopupPlacement.Align = .end, height: CGFloat = 28,
         expands: Bool = false, verbatim: Bool = false, alignsItemWithTrigger: Bool = false,
         nativeAccessibility: Bool = true, optionIdentifier: ((Value) -> String)? = nil) {
        self.title = title
        _selection = selection
        self.options = options.map { Option(value: $0.0, label: $0.1) }
        self.width = width
        self.minWidth = minWidth
        self.defaultValue = defaultValue
        self.align = align
        self.height = height
        self.expands = expands
        self.verbatim = verbatim
        self.alignsItemWithTrigger = alignsItemWithTrigger
        self.nativeAccessibility = nativeAccessibility
        self.optionIdentifier = optionIdentifier
    }

    private func menuTitle(_ option: Option) -> String {
        let label = verbatim ? option.label : NSLocalizedString(option.label, comment: "")
        return option.value == defaultValue ? String(localized: "\(label) (default)") : label
    }

    private var placement: T3PopupPlacement {
        var placement = T3PopupPlacement(align: alignsItemWithTrigger ? .start : align, matchesAnchorWidth: true)
        if alignsItemWithTrigger {
            // in-data-[side=none]:min-w-[calc(var(--anchor-width)+1.25rem)] on the rows, inside p-1.
            placement.extraMinWidth = 20 + T3Menu.padding * 2
            placement.alignedItem = options.firstIndex { $0.value == selection } ?? 0
            placement.alignedTextInset = height >= 32 ? 11 : 9
        }
        return placement
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3Select.body")
        let current = options.first { $0.value == selection }?.label ?? ""
        Button {
            guard !hosted else { return open.toggle() }
            // Outside a popup host (a sheet without one) the choices open as a native menu.
            anchor.popUp(options.map(menuTitle), selected: options.firstIndex { $0.value == selection }) { index in
                selection = options[index].value
            }
        } label: {
            T3SelectTrigger(width: width, minWidth: minWidth, height: height, expands: expands, open: open) {
                if verbatim { Text(verbatim: current) } else { Text(localized: current) }
            }
        }
        .buttonStyle(.plain)
        .background(T3MenuAnchorView(anchor: anchor))
        .t3Popup(isPresented: $open, placement: placement) {
            T3Menu(items: options.map { option in
                .radio(menuTitle(option), verbatim: true, selected: option.value == selection,
                       identifier: optionIdentifier?(option.value)) {
                    selection = option.value
                }
            }, style: .select, highlighted: options.firstIndex { $0.value == selection }, dismiss: { open = false })
        }
        .modifier(T3SelectAccessibility(native: nativeAccessibility, title: title, verbatim: verbatim,
                                        current: current, selection: $selection, options: options))
    }
}

private struct T3SelectAccessibility<Value: Hashable>: ViewModifier {
    let native: Bool
    let title: String
    let verbatim: Bool
    let current: String
    @Binding var selection: Value
    let options: [T3Select<Value>.Option]

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("T3SelectAccessibility.body")
        if native {
            content.accessibilityRepresentation {
                Picker(LocalizedStringKey(title), selection: $selection) {
                    ForEach(options, id: \.value) { option in
                        (verbatim ? Text(verbatim: option.label) : Text(localized: option.label)).tag(option.value)
                    }
                }
                .pickerStyle(.menu)
            }
        } else {
            content
                .accessibilityLabel(Text(localized: title))
                .accessibilityValue(verbatim ? Text(verbatim: current) : Text(localized: current))
        }
    }
}

/// The select's trigger (`SelectTrigger`): the value in 14pt, then a 14pt chevron at 70%, in the bordered field
/// chrome. `width` nil fits it to the value; `expands` fills the offered width. `open` drops the shadow while
/// the popup shows.
struct T3SelectTrigger<Value: View>: View {
    var width: CGFloat? = 160
    /// With `width` nil, the least the trigger measures (`min-w-36` is 144).
    var minWidth: CGFloat?
    var height: CGFloat = 28
    var expands = false
    var open = false
    @ViewBuilder let value: Value
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3SelectTrigger.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let inset: CGFloat = height >= 32 ? 11 : 9
        HStack(spacing: height >= 32 ? 8 : 6) {
            value
                .t3Font(size: 14)
                .foregroundStyle(palette.foreground)
                .lineLimit(1)
            if width != nil || minWidth != nil || expands { Spacer(minLength: 0) }
            LucideIcon(.chevronDown, size: 14)
                .foregroundStyle(palette.mutedForeground.opacity(0.7))
                .padding(.trailing, -4)
        }
        .frame(width: expands ? nil : width.map { $0 - inset * 2 })
        .frame(minWidth: width == nil && !expands ? minWidth.map { $0 - inset * 2 } : nil)
        .frame(maxWidth: expands ? .infinity : nil)
        .fixedSize(horizontal: width == nil && !expands, vertical: false)
        .modifier(T3FieldChrome(height: height, pressed: open))
        .contentShape(Rectangle())
        .opacity(isEnabled ? 1 : 0.64)
    }
}

/// Holds the AppKit view a pop-up menu is positioned against.
final class T3MenuAnchor {
    fileprivate weak var view: NSView?

    func popUp(_ titles: [String], selected: Int?, choose: @escaping (Int) -> Void) {
        guard let view else { return }
        let target = Target(choose: choose)
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (index, title) in titles.enumerated() {
            let item = NSMenuItem(title: title, action: #selector(Target.choose(_:)), keyEquivalent: "")
            item.target = target
            item.tag = index
            item.state = index == selected ? .on : .off
            menu.addItem(item)
        }
        menu.minimumWidth = view.bounds.width
        // T3 Code aligns select popups to the trigger's trailing edge.
        let x = view.bounds.width - max(menu.size.width, view.bounds.width)
        withExtendedLifetime(target) {
            menu.popUp(positioning: nil, at: NSPoint(x: x, y: view.isFlipped ? view.bounds.height + 4 : -4), in: view)
        }
    }

    private final class Target: NSObject {
        let choose: (Int) -> Void
        init(choose: @escaping (Int) -> Void) { self.choose = choose }
        @objc func choose(_ item: NSMenuItem) { choose(item.tag) }
    }
}

struct T3MenuAnchorView: NSViewRepresentable {
    let anchor: T3MenuAnchor

    func makeNSView(context: Context) -> NSView {
        DiagnosticActivity.shared.count("T3MenuAnchorView.makeNSView")
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        DiagnosticActivity.shared.count("T3MenuAnchorView.updateNSView")
        anchor.view = view
    }
}

/// Segmented control: track at input 40%, 24pt segments with radius 6.
struct T3SegmentedControl<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(value: Value, label: String, id: String?)]
    /// Expose a native segmented control to accessibility instead of one button per option.
    var nativeAccessibility = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(_ title: String, selection: Binding<Value>, options: [(Value, String, String?)], nativeAccessibility: Bool = false) {
        self.title = title
        _selection = selection
        self.options = options.map { (value: $0.0, label: $0.1, id: $0.2) }
        self.nativeAccessibility = nativeAccessibility
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3SegmentedControl.body")
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let selected = option.value == selection
                Button { selection = option.value } label: {
                    Text(localized: option.label)
                        .t3Font(size: 12, weight: .medium)
                        .foregroundStyle(selected ? palette.foreground : palette.mutedForeground)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background {
                            if selected {
                                T3RoundedSurface(fill: palette.segmentedSelected, radius: 6,
                                                 shadowOpacity: palette.isDark ? 0 : 0.08)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(localized: option.label))
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(option.id ?? "")
            }
        }
        .padding(2)
        .background(palette.input.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .fixedSize()
        .modifier(SegmentedAccessibility(native: nativeAccessibility, title: title, selection: $selection,
                                         options: options.map { ($0.value, $0.label) }))
    }
}

private struct SegmentedAccessibility<Value: Hashable>: ViewModifier {
    let native: Bool
    let title: String
    @Binding var selection: Value
    let options: [(Value, String)]

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("SegmentedAccessibility.body")
        if native {
            content.accessibilityRepresentation {
                Picker(LocalizedStringKey(title), selection: $selection) {
                    ForEach(options, id: \.0) { option in Text(localized: option.1).tag(option.0) }
                }
                .pickerStyle(.segmented)
            }
        } else {
            content
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text(localized: title))
        }
    }
}

/// Keyboard key chip.
struct T3Kbd: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(_ text: String) { self.text = text }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3Kbd.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Text(localized: text)
            .t3Font(size: 12, weight: .medium)
            .foregroundStyle(palette.mutedForeground)
            .padding(.horizontal, 4)
            .frame(minWidth: 20, minHeight: 20)
            .background(palette.kbdFill, in: RoundedRectangle(cornerRadius: 4))
    }
}

/// Small text buttons used in settings: xs (24pt, 12pt text) and sm outline/destructive (28pt).
struct T3SmallButtonStyle: ButtonStyle {
    enum Kind { case ghost, outline, destructiveOutline, primary }
    var kind: Kind = .outline
    var height: CGFloat = 28
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("T3SmallButtonStyle.makeBody")
        Chrome(configuration: configuration, kind: kind, height: height, palette: T3Palette(colorScheme, t3Themes),
               isEnabled: isEnabled)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let kind: Kind
        let height: CGFloat
        let palette: T3Palette
        let isEnabled: Bool
        @State private var hovering = false

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            configuration.label
                .t3Font(size: height <= 24 ? 12 : 14, weight: .medium)
                .lineLimit(1)
                .foregroundStyle(foreground)
                .padding(.horizontal, height <= 24 ? 7 : 9)
                .frame(height: height)
                .background(fill, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    switch kind {
                    case .outline: RoundedRectangle(cornerRadius: 8).strokeBorder(palette.outlineBorder)
                    case .destructiveOutline:
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(hovering ? palette.destructive.opacity(0.32) : palette.outlineBorder)
                    default: EmptyView()
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .opacity(isEnabled ? 1 : 0.64)
                .onHover { hovering = $0 && isEnabled }
        }

        private var foreground: Color {
            switch kind {
            case .primary: palette.primaryForeground
            case .destructiveOutline: palette.destructiveForeground
            case .ghost: hovering ? palette.foreground : palette.mutedForeground
            case .outline: palette.foreground
            }
        }

        private var fill: Color {
            switch kind {
            case .primary: palette.primary.opacity(hovering ? 0.9 : 1)
            case .ghost: hovering ? palette.accentFill : .clear
            case .outline: hovering ? (palette.isDark ? Color.white.opacity(0.07) : Color(hex: 0xF4F4F5, opacity: 0.5))
                                    : palette.outlineFill
            case .destructiveOutline: hovering ? palette.destructive.opacity(0.04) : palette.outlineFill
            }
        }
    }
}

/// Identified descriptions (paths) stay selectable and expose their text as the accessibility value.
private struct SelectableWhenIdentified: ViewModifier {
    let identified: Bool

    func body(content: Content) -> some View {
        let _ = DiagnosticActivity.shared.count("SelectableWhenIdentified.body")
        if identified { content.textSelection(.enabled) } else { content }
    }
}

/// Settings switch: the native small switch (32×18, closest to T3 Code's 30×18) in the primary blue, with no
/// visible label so the row title reads as its label. Keeps native press and value accessibility.
struct SettingsSwitch: View {
    let title: String
    @Binding var isOn: Bool

    init(_ title: String, isOn: Binding<Bool>) {
        self.title = title
        _isOn = isOn
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SettingsSwitch.body")
        Toggle("", isOn: $isOn)
            .toggleStyle(T3SwitchStyle())
            .accessibilityLabel(Text(localized: title))
    }
}

/// T3 Code's Switch (ui/switch.tsx) instead of macOS's wider native switch: a 30×18 track (26×16 when
/// `small`) with a 2pt inset and a round thumb, primary when on and the input color when off.
/// VoiceOver and the window tests still see a native switch.
struct T3SwitchStyle: ToggleStyle {
    var small = false

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("T3SwitchStyle.makeBody")
        T3Switch(configuration: configuration, thumbSize: small ? 14 : 16)
    }
}

private struct T3Switch: View {
    let configuration: ToggleStyleConfiguration
    /// T3 Code's `--thumb-size`: the track is one size plus 2 tall and two sizes minus 2 wide.
    let thumbSize: CGFloat
    @FocusState private var focused: Bool
    @State private var pressed = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3Switch.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let on = configuration.isOn
        ZStack(alignment: on ? .trailing : .leading) {
            Capsule().fill(on ? palette.primary : palette.input)
            Capsule()
                .fill(on || colorScheme == .light ? palette.canvas : palette.mutedForeground)
                .frame(width: (thumbSize - 2) * (pressed ? 1.1 : 1), height: thumbSize - 2)
                .modifier(OptionalDropShadow(opacity: palette.isDark ? 0 : 0.05))
                .padding(2)
        }
        .frame(width: thumbSize * 2 - 2, height: thumbSize + 2)
        .overlay {
            if focused { Capsule().strokeBorder(palette.ring, lineWidth: 2) }
        }
        .animation(.easeOut(duration: 0.15), value: on)
        .animation(.easeOut(duration: 0.1), value: pressed)
        .opacity(isEnabled ? 1 : 0.64)
        .contentShape(Capsule())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in if isEnabled { pressed = true } }
            .onEnded { drag in
                pressed = false
                let inside = drag.location.x >= 0 && drag.location.x <= thumbSize * 2 - 2 &&
                    drag.location.y >= 0 && drag.location.y <= thumbSize + 2
                if isEnabled && inside { configuration.isOn.toggle() }
            })
        .focusable(isEnabled)
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.space) {
            configuration.isOn.toggle()
            return .handled
        }
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

/// T3 Code's AdvancedSettings: a 40pt "Advanced" row at the end of a section card that folds its rows away.
/// It opens on its own when settings search lands on one of `targets`. Put a `SettingsDivider()` before it.
struct SettingsAdvancedGroup<Content: View>: View {
    var targets: [SettingsAnchor] = []
    @ViewBuilder let content: Content
    @State private var open = false
    @State private var hovering = false
    @Environment(\.settingsDestination) private var destination
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    init(targets: [SettingsAnchor] = [], @ViewBuilder content: () -> Content) {
        self.targets = targets
        self.content = content()
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SettingsAdvancedGroup.body")
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) { open.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .t3Font(size: 11, weight: .medium)
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Text("Advanced")
                    Spacer(minLength: 0)
                }
                .t3Font(size: 12, weight: .medium)
                .foregroundStyle(hovering ? palette.foreground : palette.mutedForeground)
                .padding(.horizontal, 16)
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityAddTraits(open ? .isSelected : [])
            .accessibilityIdentifier("settings-advanced")
            if open {
                SettingsDivider()
                content
            }
        }
        .onAppear { if let anchor = destination?.anchor, targets.contains(anchor) { open = true } }
        .onChange(of: destination) { _, next in
            if let anchor = next?.anchor, targets.contains(anchor) { open = true }
        }
    }
}

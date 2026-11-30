import SwiftUI

/// Usage › Limits: each signed-in account's windows, after T3 Code's UsageLimitsPooled with one account per provider.
struct ProviderLimitsSection: View {
    @ObservedObject var store: ProviderLimitsStore
    let providers: [Provider]
    let now: Date
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        VStack(alignment: .leading, spacing: 32) {
            if providers.isEmpty {
                Text("No signed-in account reports subscription limits. Sign in to Claude, ChatGPT or GitHub Copilot in Settings › Providers.")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("usage-limits-empty")
            }
            ForEach(providers, id: \.self) { provider in
                section(provider, palette: palette)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func section(_ provider: Provider, palette: T3Palette) -> some View {
        let reading = store.limits[provider]
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ProviderLogoMark(provider: provider).frame(width: 16, height: 16)
                Text(verbatim: reading?.title ?? provider.label)
                    .font(.system(size: 13, weight: .medium))
                    .accessibilityAddTraits(.isHeader)
            }
            if let reading {
                if let failure = reading.failure {
                    Text(failure.message)
                        .font(.system(size: 13))
                        .foregroundStyle(palette.mutedForeground)
                        .accessibilityIdentifier("usage-limits-failure-\(provider.rawValue)")
                } else if reading.windows.isEmpty {
                    Text("This account reports no limits.")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.mutedForeground)
                }
                ForEach(reading.windows) { window in
                    LimitWindowCard(window: window, color: provider.limitsColor(palette), now: now)
                        .opacity(reading.failure == nil ? 1 : 0.5)
                        .accessibilityIdentifier("usage-limit-\(provider.rawValue)-\(window.id)")
                }
            } else {
                Text("Reading limits…")
                    .font(.system(size: 13))
                    .foregroundStyle(palette.mutedForeground)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usage-limits-\(provider.rawValue)")
    }
}

extension Provider {
    /// T3 Code's `barColor`: Claude keeps its brand color, the others draw in the text color.
    func limitsColor(_ palette: T3Palette) -> Color { logo?.brandColor ?? palette.foreground }
}

/// One window as T3 Code's PoolWindowCard: the share left with the pace icon, then the bar.
private struct LimitWindowCard: View {
    let window: ProviderLimitWindow
    let color: Color
    let now: Date
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: window.title)
                    .font(.system(size: 13, weight: .medium))
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: "\(window.remainingPercent)%")
                        .font(.system(size: 30, weight: .semibold))
                        .monospacedDigit()
                    Text("left", comment: "Remaining usage percentage")
                        .font(.system(size: 13))
                        .foregroundStyle(palette.mutedForeground)
                    if let pace = window.pace(at: now) {
                        LimitPaceIcon(pace: pace)
                    }
                }
            }
            .frame(width: 176, alignment: .leading)
            LimitBar(window: window, color: color, now: now, height: 32, showsReset: true)
        }
        .padding(16)
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border.opacity(0.6)) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: window.title))
        .accessibilityValue(Text(verbatim: window.summary(at: now)))
    }
}

extension ProviderLimitWindow {
    /// The tooltip and accessibility value: the share left, then when it resets.
    func summary(at now: Date) -> String {
        var lines = [String(localized: "\(remainingPercent)% left")]
        if let resetsAt {
            let seconds = resetsAt.timeIntervalSince(now)
            let date = resetsAt.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            lines.append(seconds > 0 ? String(localized: "Resets \(date) (in \(Self.duration(seconds)))")
                                     : String(localized: "Resets momentarily"))
        }
        return lines.joined(separator: "\n")
    }
}

/// T3 Code's PaceIcon: trending up ahead of pace, a gauge on pace, trending down under it.
struct LimitPaceIcon: View {
    let pace: ProviderLimitWindow.Pace
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        Group {
            switch pace {
            case .ahead: Image(systemName: "chart.line.uptrend.xyaxis").font(.system(size: 11, weight: .medium))
            case .on: LucideIcon(.gauge, size: 14)
            case .under: Image(systemName: "chart.line.downtrend.xyaxis").font(.system(size: 11, weight: .medium))
            }
        }
        .foregroundStyle(pace == .ahead ? T3Palette(colorScheme, t3Themes).warning : T3Palette(colorScheme, t3Themes).mutedForeground)
        .frame(width: 14, height: 14)
        .help(pace.title)
        .accessibilityLabel(Text(pace.title))
    }
}

/// The share left as a filled bar, with a tick where even spending would be (T3 Code's WindowBar and PoolBar).
struct LimitBar: View {
    let window: ProviderLimitWindow
    let color: Color
    let now: Date
    let height: CGFloat
    var showsReset = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let radius = height >= 24 ? 6 : height / 2
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: radius).fill(palette.muted)
                if window.remainingPercent > 0 {
                    RoundedRectangle(cornerRadius: radius)
                        .fill(color.opacity(height >= 24 ? 0.35 : 1))
                        .frame(width: width * CGFloat(window.remainingPercent) / 100)
                }
                if let timeLeft = window.paceRemainingPercent(at: now), width >= 6 {
                    Capsule()
                        .fill(palette.foreground)
                        .frame(width: 2, height: max(4, height - 4))
                        .offset(x: min(max(3, width * CGFloat(timeLeft) / 100), width - 3) - 1)
                }
                if showsReset, let reset = window.resetsIn(at: now) {
                    Text(verbatim: reset)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(palette.foreground)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.canvas.opacity(0.85), in: RoundedRectangle(cornerRadius: 3))
                        .padding(.trailing, 6)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .frame(height: height)
        .help(window.summary(at: now))
        .accessibilityHidden(true)
    }
}

/// The composer's "Limits" tab on the card's top edge, beside Stash. It opens and closes the limits panel.
struct ComposerLimitsBadge: View {
    @ObservedObject var store: ProviderLimitsStore
    let provider: Provider
    let open: Bool
    let toggle: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let windows = store.limits[provider].flatMap { $0.failure == nil ? $0.windows : nil } ?? []
        Button(action: toggle) {
            HStack(spacing: 4) {
                ComposerShoulderIcon(glyph: .gauge)
                if windows.isEmpty {
                    Text("Limits")
                } else {
                    // Every window, so the tab says which number is which: "5h 72% · Week 41%".
                    ForEach(Array(windows.enumerated()), id: \.element.id) { index, window in
                        if index > 0 {
                            Text(verbatim: "·").foregroundStyle(palette.mutedForeground)
                        }
                        Text(verbatim: window.shortTitle).foregroundStyle(palette.mutedForeground)
                        Text(verbatim: "\(window.remainingPercent)%")
                            .fontWeight(.medium)
                            .monospacedDigit()
                    }
                }
                LucideIcon(open ? .chevronDown : .chevronUp, size: 14)
                    .foregroundStyle(palette.mutedForeground)
                    .frame(width: 24, height: 24)
            }
        }
        .buttonStyle(ComposerShoulderRowStyle(open: open))
        .accessibilityLabel(open ? Text("Close usage limits") : Text("Open usage limits"))
        .accessibilityValue(Text(verbatim: windows.map { String(localized: "\($0.title): \($0.remainingPercent)% left") }
            .joined(separator: ", ")))
        .accessibilityIdentifier("composer-limits-toggle")
        .padding(.horizontal, 4)
        .padding(.vertical, 5)
        .modifier(ComposerShoulderSurface())
        .fixedSize()
    }
}

/// The open limits panel above the composer card: the current provider's windows, after T3 Code's
/// usage-limits composer banner. It stays open until its tab closes it.
struct ComposerLimitsPanel: View {
    @ObservedObject var store: ProviderLimitsStore
    let provider: Provider
    let refresh: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let palette = T3Palette(colorScheme, t3Themes)
        let reading = store.limits[provider]
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                ComposerShoulderIcon(glyph: .gauge)
                Text("Usage limits")
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: reading?.title ?? provider.label)
                    .foregroundStyle(palette.mutedForeground)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button(action: refresh) {
                    LucideIcon(.refreshCw, size: 12)
                }
                .buttonStyle(T3IconButtonStyle(size: 24, foreground: palette.mutedForeground))
                .disabled(store.refreshing)
                .help("Refresh limits")
                .accessibilityLabel("Refresh limits")
                .accessibilityIdentifier("refresh-composer-limits")
            }
            .frame(minHeight: 24)
            TimelineView(.periodic(from: .now, by: 30)) { context in
                content(reading, now: context.date, palette: palette)
                    .padding(.leading, 28)
                    .padding(.trailing, 8)
                    .padding(.bottom, 4)
            }
        }
        .padding(4)
        .modifier(ComposerShoulderSurface())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer-limits")
    }

    @ViewBuilder
    private func content(_ reading: ProviderLimits?, now: Date, palette: T3Palette) -> some View {
        if let reading, reading.failure == nil, !reading.windows.isEmpty {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                ForEach(reading.windows) { window in
                    GridRow {
                        HStack(spacing: 8) {
                            Text(verbatim: window.title)
                                .foregroundStyle(palette.mutedForeground)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Text("\(window.remainingPercent)% left")
                                .fontWeight(.medium)
                                .monospacedDigit()
                        }
                        .frame(width: 150)
                        LimitBar(window: window, color: provider.limitsColor(palette), now: now, height: 12)
                            .frame(minWidth: 48)
                        HStack(spacing: 6) {
                            if let pace = window.pace(at: now) { LimitPaceIcon(pace: pace) }
                            Text(verbatim: window.resetsIn(at: now, short: true) ?? "")
                                .monospacedDigit()
                                .foregroundStyle(palette.mutedForeground)
                        }
                        .frame(minWidth: 72, alignment: .trailing)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: window.title))
                    .accessibilityValue(Text(verbatim: window.summary(at: now)))
                    .accessibilityIdentifier("composer-limit-\(window.id)")
                }
            }
        } else {
            Text(message(reading))
                .foregroundStyle(palette.mutedForeground)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                .accessibilityIdentifier("composer-limits-message")
        }
    }

    private func message(_ reading: ProviderLimits?) -> String {
        if let failure = reading?.failure { return failure.message }
        if reading != nil { return String(localized: "This account reports no limits.") }
        if store.refreshing || store.checkedAt == nil { return String(localized: "Reading limits…") }
        return ProviderLimits.Failure.signedOut.message
    }
}

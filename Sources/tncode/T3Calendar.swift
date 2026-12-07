import SwiftUI

/// T3 Code's Calendar (ui/calendar.tsx) in single-day mode: a month caption between previous and next buttons,
/// a weekday row and 36pt day cells. The chosen day is filled with the primary colour, today carries a dot,
/// days of the neighbouring months are muted and days before `minimum` are struck through.
/// Place it in a popup with `padding(8)` and `t3PopupSurface(radius: 12)`.
struct T3Calendar: View {
    let selection: Date
    var calendar = Calendar.current
    /// The first day that can be chosen.
    var minimum: Date?
    var today = Date()
    let select: (Date) -> Void
    @State private var month: Date
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    static let cell: CGFloat = 36

    init(selection: Date, calendar: Calendar = .current, minimum: Date? = nil, today: Date = Date(),
         select: @escaping (Date) -> Void) {
        self.selection = selection
        self.calendar = calendar
        self.minimum = minimum
        self.today = today
        self.select = select
        _month = State(initialValue: T3CalendarMonth.start(of: selection, in: calendar))
    }

    var body: some View {
        let _ = DiagnosticActivity.shared.count("T3Calendar.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let weeks = T3CalendarMonth.weeks(of: month, in: calendar)
        VStack(spacing: 4) {
            HStack(spacing: 0) {
                step(-1, glyph: .chevronLeft, label: "Go to the Previous Month", palette: palette)
                Text(verbatim: month.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
                    .month(.wide).year()))
                    .t3Font(size: 14, weight: .medium)
                    .foregroundStyle(palette.foreground)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)
                step(1, glyph: .chevronRight, label: "Go to the Next Month", palette: palette)
            }
            .frame(height: Self.cell)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(weeks.first ?? [], id: \.self) { day in
                        Text(verbatim: day.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
                            .weekday(.short)))
                            .t3Font(size: 12, weight: .medium)
                            .foregroundStyle(palette.mutedForeground.opacity(0.72))
                            .frame(width: Self.cell, height: Self.cell)
                            .accessibilityHidden(true)
                    }
                }
                ForEach(weeks, id: \.self) { week in
                    HStack(spacing: 0) {
                        ForEach(week, id: \.self) { day in dayCell(day, palette: palette) }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func step(_ months: Int, glyph: LucideGlyph, label: String, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("T3Calendar.step")
        return Button {
            if let next = calendar.date(byAdding: .month, value: months, to: month) { month = next }
        } label: {
            LucideIcon(glyph, size: 16).opacity(0.8)
        }
        .buttonStyle(T3CalendarCellStyle(palette: palette, selected: false))
        .accessibilityLabel(Text(localized: label))
    }

    private func dayCell(_ day: Date, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("T3Calendar.dayCell")
        let selected = calendar.isDate(day, inSameDayAs: selection)
        let outside = !calendar.isDate(day, equalTo: month, toGranularity: .month)
        let disabled = minimum.map { day < calendar.startOfDay(for: $0) } ?? false
        let isToday = calendar.isDate(day, inSameDayAs: today)
        return Button { select(day) } label: {
            Text(verbatim: String(calendar.component(.day, from: day)))
                .t3Font(size: 14)
                .strikethrough(disabled)
                .foregroundStyle(selected ? palette.primaryForeground
                                 : outside || disabled ? palette.mutedForeground.opacity(0.72) : palette.foreground)
                .overlay(alignment: .bottom) {
                    if isToday {
                        Circle()
                            .fill(selected ? palette.canvas : disabled ? palette.foreground.opacity(0.3) : palette.primary)
                            .frame(width: 3, height: 3)
                            .offset(y: 5)
                    }
                }
        }
        .buttonStyle(T3CalendarCellStyle(palette: palette, selected: selected))
        .padding(.vertical, 1)
        .disabled(disabled)
        .opacity(disabled ? 0.64 : 1)
        .accessibilityLabel(Text(verbatim: day.formatted(Date.FormatStyle(date: .complete, time: .omitted,
                                                                           calendar: calendar,
                                                                           timeZone: calendar.timeZone))))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A calendar button: 36×36, radius 8, accent fill on hover, primary fill when chosen.
private struct T3CalendarCellStyle: ButtonStyle {
    let palette: T3Palette
    let selected: Bool

    func makeBody(configuration: Configuration) -> some View {
        let _ = DiagnosticActivity.shared.count("T3CalendarCellStyle.makeBody")
        Chrome(configuration: configuration, palette: palette, selected: selected)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let palette: T3Palette
        let selected: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            let _ = DiagnosticActivity.shared.count("Chrome.body")
            configuration.label
                .foregroundStyle(palette.foreground)
                .frame(width: T3Calendar.cell, height: T3Calendar.cell)
                .background(selected ? palette.primary : hovering && isEnabled ? palette.accentFill : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .onHover { hovering = $0 }
        }
    }
}

/// The days a month grid shows.
enum T3CalendarMonth {
    static func start(of date: Date, in calendar: Calendar) -> Date {
        calendar.date(from: calendar.dateComponents([.year, .month], from: date)) ?? date
    }

    /// Whole weeks covering `month`, starting on the calendar's first weekday, with the neighbouring months' days
    /// filling the first and last week (`showOutsideDays`).
    static func weeks(of month: Date, in calendar: Calendar) -> [[Date]] {
        let first = start(of: month, in: calendar)
        guard let days = calendar.range(of: .day, in: .month, for: first)?.count else { return [] }
        let lead = (calendar.component(.weekday, from: first) - calendar.firstWeekday + 7) % 7
        let cells = Int((Double(lead + days) / 7).rounded(.up)) * 7
        let all = (0..<cells).compactMap { calendar.date(byAdding: .day, value: $0 - lead, to: first) }
        return stride(from: 0, to: all.count, by: 7).map { Array(all[$0..<min($0 + 7, all.count)]) }
    }
}

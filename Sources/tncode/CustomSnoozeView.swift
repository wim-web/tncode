import SwiftUI

/// T3 Code's CustomSnoozeDialog: header, a date-and-time or duration form, and a footer band with
/// "Edit snooze options" on the left and Cancel / Snooze on the right. Present it with `t3Dialog(item:width: 448)`,
/// which draws the card around it.
struct CustomSnoozeView: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case date = "Date and time"
        case duration = "Duration"

        var id: Self { self }
    }

    @State private var mode: Mode = .date
    @State private var date: String
    @State private var time: String
    @State private var amount = "2"
    @State private var unit: ThreadSnoozeSchedule.Unit = .hours
    @State private var error: String?
    @State private var choosingDate = false
    @State private var unitMenu = T3MenuAnchor()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    let model: WorkspaceModel
    let target: ThreadSnoozeTarget
    let editOptions: () -> Void
    let close: (Bool) -> Void

    static let width: CGFloat = 448

    init(model: WorkspaceModel, target: ThreadSnoozeTarget, editOptions: @escaping () -> Void,
         close: @escaping (Bool) -> Void) {
        self.model = model
        self.target = target
        self.editOptions = editOptions
        self.close = close
        let fields = ThreadSnoozeSchedule.localFields(for: model.initialCustomSnoozeDate)
        _date = State(initialValue: fields.date)
        _time = State(initialValue: fields.time)
    }

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            T3DialogHeader(title: String(localized: "Custom snooze"),
                           description: String(localized: "Choose when snoozed threads return to your inbox."),
                           bottomPadding: 12)
            VStack(alignment: .leading, spacing: 16) {
                modePicker
                if mode == .date {
                    HStack(alignment: .top, spacing: 12) {
                        field("Date") { dateButton }
                        field("Time") {
                            TextField("Time", text: $time, prompt: Text(verbatim: "HH:MM"))
                                .textFieldStyle(T3TextFieldStyle(height: 32))
                                .labelsHidden()
                                .accessibilityIdentifier("snooze-time")
                                .onChange(of: time) { error = nil }
                        }
                    }
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        field("Snooze for") { durationField }
                        field("Unit") { unitSelect }
                    }
                }
                if let error {
                    Text(error)
                        .font(.system(size: 14))
                        .foregroundStyle(palette.destructiveForeground)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("snooze-validation-error")
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 4)
            .padding(.bottom, 24)
            T3DialogFooter {
                Button(action: editOptions) {
                    HStack(spacing: 8) {
                        Image(systemName: "slider.horizontal.3").font(.system(size: 13))
                        Text("Edit snooze options")
                    }
                }
                .buttonStyle(T3DialogButtonStyle(kind: .ghostMuted))
                .accessibilityIdentifier("edit-snooze-options")
                Spacer(minLength: 0)
                Button("Cancel") { close(false) }
                    .buttonStyle(T3DialogButtonStyle(kind: .outline))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("cancel-custom-snooze")
                Button("Snooze", action: submit)
                    .buttonStyle(T3DialogButtonStyle(kind: .primary))
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("confirm-custom-snooze")
            }
        }
        .frame(width: Self.width)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Custom snooze"))
    }

    /// Label above its control: 14pt medium, 8pt apart, each column half the row.
    private func field<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(localized: label)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(palette.foreground)
            control()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Full-width segmented toggle group (ui/toggle-group.tsx `variant="segmented"`).
    private var modePicker: some View {
        HStack(spacing: 2) {
            ForEach(Mode.allCases) { item in
                let selected = item == mode
                Button {
                    mode = item
                    error = nil
                } label: {
                    Text(localized: item.rawValue)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(selected ? palette.foreground : palette.mutedForeground)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
                        .background(selected ? (palette.isDark ? palette.input.opacity(0.72) : palette.canvas) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .shadow(color: .black.opacity(selected && !palette.isDark ? 0.1 : 0), radius: 1, y: 1)
                        .contentShape(RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(palette.input.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityRepresentation {
            Picker("Schedule type", selection: $mode) {
                ForEach(Mode.allCases) { item in Text(localized: item.rawValue).tag(item) }
            }
            .pickerStyle(.segmented)
        }
        .accessibilityIdentifier("snooze-schedule-type")
        .onChange(of: mode) { error = nil }
    }

    private var selectedDay: Date? {
        let parts = date.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return ThreadSnoozeSchedule.localCalendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    /// Outline button showing the day ("Nov 29, 2026") that opens a calendar, as T3 Code's date popover.
    private var dateButton: some View {
        let calendar = ThreadSnoozeSchedule.localCalendar
        let day = selectedDay ?? model.initialCustomSnoozeDate
        let style = Date.FormatStyle(date: .abbreviated, time: .omitted, calendar: calendar, timeZone: calendar.timeZone)
        return Button { choosingDate = true } label: {
            HStack(spacing: 8) {
                Text(verbatim: day.formatted(style)).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "calendar")
                    .font(.system(size: 14))
                    .foregroundStyle(palette.mutedForeground)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(T3DialogButtonStyle(kind: .outline))
        .accessibilityValue(Text(verbatim: day.formatted(style)))
        .accessibilityIdentifier("snooze-date")
        .popover(isPresented: $choosingDate, arrowEdge: .bottom) {
            DatePicker("Choose snooze date", selection: Binding(get: { day }, set: { picked in
                date = ThreadSnoozeSchedule.localFields(for: picked, calendar: calendar).date
                choosingDate = false
                error = nil
            }), in: calendar.startOfDay(for: Date())..., displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
                .environment(\.calendar, calendar)
                .environment(\.timeZone, calendar.timeZone)
                .padding(12)
                .accessibilityIdentifier("snooze-date-calendar")
        }
    }

    /// NumberField group: − input +, inside one bordered 32pt field.
    private var durationField: some View {
        HStack(spacing: 0) {
            stepButton("minus", label: "Decrease duration", id: "snooze-duration-decrement", by: -1)
            TextField("Snooze for", text: $amount)
                .textFieldStyle(.plain)
                .labelsHidden()
                .font(.system(size: 14))
                .monospacedDigit()
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("snooze-duration")
                .onChange(of: amount) { error = nil }
            stepButton("plus", label: "Increase duration", id: "snooze-duration-increment", by: 1)
        }
        .frame(height: 32)
        .background(palette.fieldFill, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.input) }
        .shadow(color: .black.opacity(0.05), radius: 1, y: 1)
    }

    private func stepButton(_ symbol: String, label: String, id: String, by step: Double) -> some View {
        Button {
            let value = max(0, (Double(amount.trimmingCharacters(in: .whitespaces)) ?? 0) + step)
            amount = value.rounded() == value ? String(Int(value)) : String(value)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 38, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(SnoozeStepStyle(palette: palette))
        .accessibilityLabel(Text(localized: label))
        .accessibilityIdentifier(id)
    }

    /// Select trigger (32pt, chevron) that opens the unit menu below itself.
    private var unitSelect: some View {
        let units = ThreadSnoozeSchedule.Unit.allCases
        return Button {
            unitMenu.popUp(units.map { NSLocalizedString($0.rawValue, comment: "") },
                           selected: units.firstIndex(of: unit)) { index in
                unit = units[index]
                error = nil
            }
        } label: {
            HStack(spacing: 6) {
                Text(localized: unit.rawValue)
                    .font(.system(size: 14))
                    .foregroundStyle(palette.foreground)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.mutedForeground.opacity(0.7))
            }
            .modifier(T3FieldChrome(height: 32))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(T3MenuAnchorView(anchor: unitMenu))
        .accessibilityRepresentation {
            Picker("Unit", selection: $unit) {
                ForEach(ThreadSnoozeSchedule.Unit.allCases) { item in Text(localized: item.rawValue).tag(item) }
            }
            .pickerStyle(.menu)
        }
        .accessibilityIdentifier("snooze-duration-unit")
    }

    private func submit() {
        do {
            switch mode {
            case .date: try model.snooze(target, date: date, time: time)
            case .duration: try model.snooze(target, amount: amount, unit: unit)
            }
            close(true)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// NumberField's − and + halves: muted glyph, accent fill on hover.
private struct SnoozeStepStyle: ButtonStyle {
    let palette: T3Palette

    func makeBody(configuration: Configuration) -> some View {
        Chrome(configuration: configuration, palette: palette)
    }

    private struct Chrome: View {
        let configuration: ButtonStyleConfiguration
        let palette: T3Palette
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering ? palette.foreground : palette.mutedForeground)
                .background(hovering || configuration.isPressed ? palette.accentFill : .clear,
                            in: RoundedRectangle(cornerRadius: 7))
                .onHover { hovering = $0 }
        }
    }
}

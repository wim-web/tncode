import SwiftUI

/// T3 Code's thread status label in the sidebar (ThreadStatusLabel): a small dot and a word, the dot pulsing
/// while the agent works.
struct ThreadTurnStatusLabel: View {
    let status: WorkspaceModel.BackgroundTurnStatus
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dimmed = false

    var body: some View {
        let color = self.color
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .opacity(dimmed ? 0.35 : 1)
            Text(localized: label)
                .font(.system(size: 10))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .fixedSize()
        .help(Text(localized: label))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(localized: label))
        .accessibilityIdentifier("thread-turn-status")
        .onAppear { pulse() }
        .onChange(of: status) { pulse() }
    }

    private var pulses: Bool { status == .working && !reduceMotion }

    private func pulse() {
        guard pulses else {
            dimmed = false
            return
        }
        withAnimation(.easeInOut(duration: 1).repeatForever(autoreverses: true)) { dimmed = true }
    }

    private var label: String {
        switch status {
        case .working: "Working"
        case .pendingApproval: "Pending Approval"
        case .awaitingInput: "Awaiting Input"
        }
    }

    /// Tailwind's sky, amber and indigo: the 600 shade in light mode, the 300 shade in dark mode.
    private var color: Color {
        let dark = colorScheme == .dark
        switch status {
        case .working:
            return dark ? Color(red: 125 / 255, green: 211 / 255, blue: 252 / 255).opacity(0.8)
                : Color(red: 2 / 255, green: 132 / 255, blue: 199 / 255)
        case .pendingApproval:
            return dark ? Color(red: 252 / 255, green: 211 / 255, blue: 77 / 255).opacity(0.9)
                : Color(red: 217 / 255, green: 119 / 255, blue: 6 / 255)
        case .awaitingInput:
            return dark ? Color(red: 165 / 255, green: 180 / 255, blue: 252 / 255).opacity(0.9)
                : Color(red: 79 / 255, green: 70 / 255, blue: 229 / 255)
        }
    }
}

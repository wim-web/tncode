import Darwin
import Foundation
import IOKit
import SwiftUI
import SystemConfiguration

/// T3 Code's environment item (ServerEnvironmentLabel and ServerEnvironmentMachine): the machine a thread runs on,
/// by the name macOS gives it in Sharing settings, with an icon for its kind. Every tncode thread runs on this Mac.
struct SidebarEnvironment: Equatable {
    enum Machine: Equatable {
        case laptop, desktop, macMini, macStudio, server

        /// machineKindFromAppleProductName, for IOKit's marketing name or the `hw.model` identifier.
        init?(productName: String) {
            let name = productName.lowercased().filter { !$0.isWhitespace }
            if name.hasPrefix("macmini") { self = .macMini }
            else if name.hasPrefix("macstudio") { self = .macStudio }
            else if name.hasPrefix("macbook") { self = .laptop }
            else if name.hasPrefix("imac") || name.hasPrefix("macpro") { self = .desktop }
            else { return nil }
        }
    }

    let label: String
    let machine: Machine

    /// This Mac, read once: its computer name, else its host name; Apple silicon names its model through IOKit and
    /// Intel through `hw.model`. A machine T3 Code cannot tell shows as a server, as T3 Code draws one.
    static let local = SidebarEnvironment(
        label: computerName() ?? hostName() ?? String(localized: "This Mac"),
        machine: productName().flatMap(Machine.init(productName:))
            ?? hardwareModel().flatMap(Machine.init(productName:)) ?? .server
    )

    private static func computerName() -> String? {
        nonEmpty(SCDynamicStoreCopyComputerName(nil, nil) as String?)
    }

    private static func hostName() -> String? {
        var bytes = [CChar](repeating: 0, count: 256)
        guard gethostname(&bytes, bytes.count) == 0 else { return nil }
        return nonEmpty(String(cString: bytes))
    }

    private static func productName() -> String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        guard let data = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Data else { return nil }
        return nonEmpty(String(decoding: data.prefix { $0 != 0 }, as: UTF8.self))
    }

    private static func hardwareModel() -> String? {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return nil }
        return nonEmpty(String(cString: bytes))
    }

    private static func nonEmpty(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// EnvironmentMachineIcon: Lucide's laptop, monitor and server, and T3 Code's own Mac mini and Mac Studio outlines.
struct EnvironmentMachineIcon: View {
    let machine: SidebarEnvironment.Machine
    var size: CGFloat = 14

    var body: some View {
        let _ = DiagnosticActivity.shared.count("EnvironmentMachineIcon.body")
        switch machine {
        case .laptop: LucideIcon(.laptop, size: size)
        case .desktop: LucideIcon(.monitor, size: size)
        case .server: LucideIcon(.server, size: size)
        case .macMini, .macStudio:
            let studio = machine == .macStudio
            ZStack {
                MacMachineShape(studio: studio, part: .body)
                    .stroke(style: StrokeStyle(lineWidth: size * 1.75 / 24, lineCap: .round, lineJoin: .round))
                MacMachineShape(studio: studio, part: .lights).fill()
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        }
    }
}

/// MacMiniIcon and MacStudioIcon on Lucide's 24-unit grid: the case, then its light or its row of front ports.
private struct MacMachineShape: Shape {
    enum Part { case body, lights }

    let studio: Bool
    let part: Part

    func path(in rect: CGRect) -> Path {
        DiagnosticActivity.shared.count("MacMachineShape.path")
        let scale = min(rect.width, rect.height) / 24
        var path = Path()
        switch (part, studio) {
        case (.body, false):
            path.addRoundedRect(in: CGRect(x: 3, y: 6, width: 18, height: 12), cornerSize: CGSize(width: 2.5, height: 2.5))
        case (.body, true):
            path.addRoundedRect(in: CGRect(x: 3, y: 5, width: 18, height: 14), cornerSize: CGSize(width: 2, height: 2))
        case (.lights, false):
            path.addEllipse(in: CGRect(x: 6.5, y: 11, width: 2, height: 2))
        case (.lights, true):
            for x in [7.0, 11.0, 15.0] {
                path.addEllipse(in: CGRect(x: x - 0.875, y: 15 - 0.875, width: 1.75, height: 1.75))
            }
        }
        return path.applying(CGAffineTransform(translationX: rect.midX - 12 * scale, y: rect.midY - 12 * scale)
            .scaledBy(x: scale, y: scale))
    }
}

/// T3 Code's issue badge (SidebarThreadRow's issueBadge): the issue's number, or `+count` for several. The thread
/// keeps no issue state, so it shows as T3 Code shows one it has not read, in the muted color.
struct SidebarIssueBadge: Equatable {
    let text: String
    let label: String

    init?(_ links: [ThreadIssueLink]) {
        guard let first = links.first else { return nil }
        if links.count == 1 {
            text = "\(first.reference.number)"
            label = String(localized: "Issue #\(first.reference.number): \(first.title)")
        } else {
            text = "+\(links.count)"
            label = String(localized: "\(links.count) linked issues")
        }
    }
}

/// What a sidebar row says about the work still running in its thread (T3 Code's running terminals and running
/// subagents items).
enum SidebarRunningWork {
    static func subagentsLabel(_ count: Int) -> String {
        count == 1 ? String(localized: "1 subagent running") : String(localized: "\(count) subagents running")
    }

    static func terminalsLabel(_ count: Int) -> String {
        count == 1 ? String(localized: "1 terminal process running. Open terminal")
            : String(localized: "\(count) terminal processes running. Open terminal")
    }
}

/// T3 Code's running terminal ids for the sidebar: how many of each thread's terminals run a process in their shell.
/// Shells say nothing when a command starts, so this reads them every two seconds while any terminal is open.
@MainActor
final class TerminalActivity: ObservableObject {
    static let shared = TerminalActivity()

    init() {
        countChanges(as: "TerminalActivity change")
    }

    @Published private(set) var runningByThread: [UUID: Int] = [:]
    private var timer: Timer?

    /// A terminal started: read now, and keep reading while one runs.
    func watch() {
        refresh()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            MainActor.assumeIsolated { TerminalActivity.shared.refresh() }
        }
    }

    func refresh() {
        let running = TerminalSessionView.runningJobsByThread()
        if running != runningByThread { runningByThread = running }
        if !TerminalSessionView.hasLiveSessions {
            timer?.invalidate()
            timer = nil
        }
    }
}

/// ThreadTerminalStatusButton's icon: a terminal that holds still, then dims, every two seconds (status-pulse), unless
/// the system asks for less motion.
struct SidebarTerminalPulse: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SidebarTerminalPulse.body")
        if reduceMotion {
            LucideIcon(.terminal, size: 14)
        } else {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let dimmed = Int(context.date.timeIntervalSinceReferenceDate) % 2 == 1
                LucideIcon(.terminal, size: 14)
                    .opacity(dimmed ? 0.5 : 1)
                    .animation(.easeInOut(duration: 0.2), value: dimmed)
            }
        }
    }
}

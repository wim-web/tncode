import AppKit
import SwiftUI

/// Thread details' Servers section (T3 Code's ThreadServersSection): the heading, a row per server, and Show more
/// or Show less once there are more than four.
struct ThreadServersSection: View {
    let servers: [ThreadLocalServer]
    /// The server being stopped (its `id`), if any.
    let stopping: String?
    /// Opens the server: in the browser panel, or in the user's browser when `external`.
    let open: (ThreadLocalServer, _ external: Bool) -> Void
    let stop: (ThreadLocalServer) -> Void
    @State private var paging = ThreadServerPaging()

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadServersSection.body")
        VStack(alignment: .leading, spacing: 0) {
            ThreadDetailsHeading(title: String(localized: "Servers"))
            ForEach(servers.prefix(paging.limit)) { server in
                ThreadServerRow(server: server, stopping: stopping == server.id, canStop: stopping == nil,
                                open: { external in open(server, external) }, stop: { stop(server) })
            }
            if paging.showsToggle(for: servers.count) {
                let hidden = paging.hidden(of: servers.count)
                ThreadDetailsMoreButton(expanded: hidden == 0, remaining: min(hidden, ThreadServerDiscovery.pageSize)) {
                    paging.toggle(for: servers.count)
                }
                .accessibilityIdentifier("details-servers-more")
            }
        }
    }
}

/// One server: a globe, `localhost:{port}` over who started it and its program, and a Stop button on hover. A click
/// opens it in the browser panel; ⌘-click or a middle click opens it in the user's browser.
struct ThreadServerRow: View {
    let server: ThreadLocalServer
    let stopping: Bool
    let canStop: Bool
    let open: (_ external: Bool) -> Void
    let stop: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadServerRow.body")
        let palette = T3Palette(colorScheme, t3Themes)
        Button { open(WorkspaceView.requestsExternalLink(NSApp.currentEvent)) } label: {
            HStack(spacing: 10) {
                ThreadDetailsIcon(glyph: .globe).frame(width: 16)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: server.address)
                        .t3Font(size: 14, weight: .medium)
                        .foregroundStyle(palette.foreground.opacity(0.85))
                        .frame(minHeight: 16)
                    Text(verbatim: server.detail)
                        .t3Font(size: 11)
                        .foregroundStyle(palette.mutedForeground)
                        .frame(minHeight: 16)
                }
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                // Room for the Stop button, which shows over the row's end.
                .padding(.trailing, 24)
            }
        }
        .buttonStyle(ThreadDetailsRowStyle(multiline: true))
        .help(Text("Open in the browser panel. ⌘-click for your browser."))
        .onMiddleClick { open(true) }
        .accessibilityLabel(Text(verbatim: "\(server.address), \(server.detail)"))
        .accessibilityIdentifier("details-server-\(server.port)")
        .overlay(alignment: .trailing) {
            Button(action: stop) {
                if stopping {
                    ThreadServerSpinner()
                } else {
                    RoundedRectangle(cornerRadius: 1.5).frame(width: 9, height: 9)
                }
            }
            .buttonStyle(T3IconButtonStyle(size: 24, foreground: palette.destructiveForeground))
            .disabled(!canStop)
            .padding(.trailing, 4)
            .opacity(hovering ? 1 : 0)
            .allowsHitTesting(hovering)
            .help(Text("Stop server"))
            .accessibilityLabel(Text("Stop localhost:\(server.port)"))
            .accessibilityIdentifier("details-server-stop-\(server.port)")
        }
        .onHover { hovering = $0 }
    }
}

/// The 12pt spinner on a server's Stop button while it stops.
private struct ThreadServerSpinner: View {
    @State private var turned = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("ThreadServerSpinner.body")
        LucideIcon(.loaderCircle, size: 12)
            .rotationEffect(.degrees(turned ? 360 : 0))
            .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: turned)
            .onAppear { turned = true }
            .accessibilityHidden(true)
    }
}

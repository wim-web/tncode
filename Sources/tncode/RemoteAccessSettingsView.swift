import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Settings → Remote access: the switch, the address devices open, and the paired devices.
struct RemoteAccessSettingsView: View {
    static let adminConsole = URL(string: "https://login.tailscale.com/admin/dns")!

    @ObservedObject var access: RemoteAccess
    let pasteboard: NSPasteboard
    @State private var removing: RemoteDevice?
    @State private var copied = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    private var palette: T3Palette { T3Palette(colorScheme, t3Themes) }

    var body: some View {
        SettingsSection("Remote access") {
            SettingsRow("Remote access",
                        description: "Read your threads, start new ones, send messages and files, and answer approvals from a phone or another computer on your tailnet. tncode sets up Tailscale Serve for it and removes it when this is off or the app quits.") {
                SettingsSwitch("Remote access", isOn: Binding(get: { access.isEnabled }, set: { access.setEnabled($0) }))
            }
            if access.isEnabled {
                SettingsDivider()
                address
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("remote-access-settings")
        if let error = access.saveError {
            SettingsMessage(String(localized: "Remote access settings could not be saved: \(error)")).padding(.horizontal, 16)
        }
        if access.isEnabled { devices }
    }

    @ViewBuilder private var address: some View {
        switch access.state {
        case .off, .starting:
            SettingsRow("Address", description: "Setting up Tailscale Serve…") {
                ProgressView().controlSize(.small)
            }
        case .ready(let url):
            SettingsRow("Address", description: url.absoluteString, descriptionID: "remote-access-address",
                        status: access.openPages > 0 ? "A device is connected now."
                                                     : "Open this address on a device signed in to your tailnet.") {
                Button {
                    pasteboard.clearContents()
                    copied = pasteboard.setString(url.absoluteString, forType: .string)
                } label: {
                    Text(localized: copied ? "Copied" : "Copy")
                }
                .buttonStyle(T3SmallButtonStyle())
                .accessibilityIdentifier("copy-remote-access-address")
            }
        case .problem(let problem):
            SettingsRow("Address", description: problem.message, descriptionID: "remote-access-problem") {
                if problem == .httpsDisabled {
                    Button("Open admin console") { NSWorkspace.shared.open(Self.adminConsole) }
                        .buttonStyle(T3SmallButtonStyle())
                }
                Button("Try again") { access.retry() }
                    .buttonStyle(T3SmallButtonStyle(kind: .primary))
                    .accessibilityIdentifier("retry-remote-access")
            }
        }
    }

    private var isReady: Bool {
        if case .ready = access.state { return true }
        return false
    }

    @ViewBuilder private var devices: some View {
        SettingsSection("Devices") {
            if let pairing = access.pairing, case .ready(let url) = access.state {
                pairingCard(pairing, address: url)
                SettingsDivider()
            }
            if access.settings.devices.isEmpty {
                SettingsRow("No paired devices", description: "A device reaches your threads only after you pair it here.") {
                    EmptyView()
                }
            } else {
                ForEach(access.settings.devices) { device in
                    if device.id != access.settings.devices.first?.id { SettingsDivider() }
                    SettingsRow(device.name, description: details(of: device)) {
                        Button("Remove") { removing = device }
                            .buttonStyle(T3SmallButtonStyle(kind: .destructiveOutline))
                    }
                }
            }
        } trailing: {
            Button("Pair a device", systemImage: "plus") { access.startPairing() }
                .disabled(!isReady || access.pairing != nil)
                .accessibilityIdentifier("pair-remote-device")
        }
        .confirmationDialog("Remove this device?", isPresented: Binding(
            get: { removing != nil },
            set: { if !$0 { removing = nil } }
        ), presenting: removing) { device in
            Button("Remove", role: .destructive) { access.remove(device) }
        } message: { device in
            Text(verbatim: String(localized: "\(device.name) will need a new pairing code to connect again."))
        }
        if let notice = access.pairingNotice {
            SettingsMessage(notice).padding(.horizontal, 16)
        }
    }

    private func details(of device: RemoteDevice) -> String {
        var parts = [device.login,
                     String(localized: "Paired \(device.pairedAt.formatted(date: .abbreviated, time: .omitted))")]
        if let seen = device.lastSeenAt {
            parts.append(String(localized: "Last seen \(seen.formatted(date: .abbreviated, time: .shortened))"))
        }
        return parts.joined(separator: " · ")
    }

    /// The address as a QR code beside the code to type, until the code is used or runs out.
    private func pairingCard(_ pairing: RemotePairing, address: URL) -> some View {
        HStack(alignment: .top, spacing: 16) {
            if let code = RemoteQRCode.image(for: address.absoluteString) {
                Image(decorative: code, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 128, height: 128)
                    .padding(8)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel(Text(verbatim: String(localized: "QR code for \(address.absoluteString)")))
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Scan the code with the device’s camera, or open the address on it. Then enter this pairing code there.")
                    .t3Font(size: 12)
                    .lineSpacing(3)
                    .foregroundStyle(palette.mutedForeground)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: pairing.display)
                    .t3Font(size: 28, weight: .semibold, design: .monospaced)
                    .foregroundStyle(palette.foreground)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("remote-pairing-code")
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let left = max(0, Int(pairing.expiresAt.timeIntervalSince(context.date).rounded(.up)))
                    Text(verbatim: String(localized: "Expires in \(Duration.seconds(left).formatted(.time(pattern: .minuteSecond)))"))
                        .t3Font(size: 12)
                        .monospacedDigit()
                        .foregroundStyle(palette.mutedForeground)
                }
                Button("Cancel") { access.cancelPairing() }
                    .buttonStyle(T3SmallButtonStyle())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
    }
}

enum RemoteQRCode {
    /// One pixel per module; the view scales it without smoothing.
    static func image(for text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext(options: [.useSoftwareRenderer: true]).createCGImage(output, from: output.extent)
    }
}

import SwiftUI

/// T3 Code's permission modes in order from most to least restrictive.
enum ToolPermission: String, CaseIterable, Codable {
    case supervised, autoAcceptEdits, auto, fullAccess

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        // Earlier builds saved Full access as Shell and edits.
        if value == "shellAndEdits" {
            self = .fullAccess
        } else if let permission = Self(rawValue: value) {
            self = permission
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unknown permissions \(value)."))
        }
    }

    var title: String {
        switch self {
        case .supervised: String(localized: "Supervised")
        case .autoAcceptEdits: String(localized: "Auto-accept edits")
        case .auto: String(localized: "Automatic review")
        case .fullAccess: String(localized: "Full access")
        }
    }

    static func offered(by provider: Provider) -> [ToolPermission] {
        if provider.isCodex || provider.isClaude || provider == .copilot { return allCases }
        return [.supervised, .autoAcceptEdits, .fullAccess]
    }

    static func builtIn(for provider: Provider) -> ToolPermission {
        if provider == .opencode { return .fullAccess }
        if provider.isAgent { return .auto }
        return .supervised
    }

    /// The mode a thread really runs in on `provider`, as T3 Code's `resolveCompatibleRuntimeMode`: a mode the
    /// provider lacks runs, and shows, as its first mode (Supervised).
    func compatible(with provider: Provider) -> ToolPermission {
        let modes = Self.offered(by: provider)
        return modes.contains(self) ? self : modes[0]
    }
}

struct ToolPermissionResolution: Equatable {
    enum Source: Equatable {
        case provider, project, delegated, automation

        var title: String {
            switch self {
            case .provider: String(localized: "Provider settings")
            case .project: String(localized: "Project settings")
            case .delegated: String(localized: "Delegated thread")
            case .automation: String(localized: "Scheduled task")
            }
        }
    }

    let mode: ToolPermission
    let source: Source

    var label: String { "\(mode.title) · \(source.title)" }
}

struct ToolApproval: Decodable {
    let requestID: String
    let threadID: UUID
    let turnID: UUID
    let tool: String
    let details: String
    /// An extension's confirm names its own question, as T3 Code shows a Pi extension's approval.
    var title: String? = nil

    var heading: String {
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return title }
        return String(localized: "Allow \(tool)?")
    }
}

enum ToolApprovalDecision: String, Encodable {
    case approve, decline
}

struct ToolApprovalResult: Encodable {
    let type = "toolApprovalResult"
    let requestID: String
    let threadID: UUID
    let turnID: UUID
    let decision: ToolApprovalDecision

    init(_ approval: ToolApproval, decision: ToolApprovalDecision) {
        requestID = approval.requestID
        threadID = approval.threadID
        turnID = approval.turnID
        self.decision = decision
    }
}

struct ToolApprovalCard: View {
    let approval: ToolApproval
    let directory: String
    let respond: (ToolApprovalDecision) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(approval.heading, systemImage: "checkmark.shield")
                .t3Font(.callout, weight: .semibold)
            Text(verbatim: directory)
                .t3Font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            ScrollView {
                Text(verbatim: approval.details)
                    .t3Font(.caption, design: .monospaced)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 90)
            .accessibilityIdentifier("tool-approval-details")
            HStack {
                Spacer()
                Button("Decline") { respond(.decline) }
                    .accessibilityIdentifier("decline-tool")
                Button("Approve") { respond(.approve) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("approve-tool")
            }
        }
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("tool-approval")
    }
}

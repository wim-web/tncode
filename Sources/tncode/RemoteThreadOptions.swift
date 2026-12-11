import Foundation

/// Where a paired device starts a thread, as the Mac draft's Workspace menu names it.
enum RemoteWorkspaceChoice: String, Codable, Equatable {
    /// The project's own checkout.
    case local
    /// A new worktree from the default base.
    case worktree
    /// The worktree the project's latest thread in one runs in.
    case previous
}

/// The Workspace menu of a thread a paired device is about to start in a project.
struct RemoteWorkspacePicker: Encodable, Equatable {
    struct Choice: Encodable, Equatable {
        let id: RemoteWorkspaceChoice
        let label: String
        /// The branch a previous worktree has checked out.
        var detail: String?
    }

    /// One choice alone for a project without a Git repository, which has no worktrees.
    let choices: [Choice]
    /// Where New thread starts here (Settings → Threads → Workspace).
    let selected: RemoteWorkspaceChoice
}

/// The composer's permissions button for a paired device: the mode a thread runs in, and where it is set.
struct RemotePermission: Encodable, Equatable {
    let mode: String
    /// "Automatic review · Project settings".
    let label: String

    init(_ resolution: ToolPermissionResolution) {
        mode = resolution.mode.rawValue
        label = resolution.label
    }
}

/// A pick in a paired device's permissions sheet: a mode, or none to follow the provider's base setting again.
struct RemotePermissionChange: Decodable, Equatable {
    let mode: String?
}

/// The permissions a paired device can pick for a thread. On the Mac the composer's button leads to the setting the
/// mode comes from; a device changes that setting here.
struct RemotePermissionPicker: Encodable, Equatable {
    /// What a pick sets.
    enum Scope: String, Encodable {
        /// The project's setting for the provider (Settings → Threads → Permissions by provider).
        case project
        /// The provider's base setting (Settings → Providers), which a thread without a project runs by.
        case provider
        /// A delegated thread's own mode.
        case thread
    }

    struct Mode: Encodable, Equatable {
        let id: String
        let title: String
        let summary: String
    }

    let chip: RemotePermission
    var scope: Scope
    /// The provider's name, and the project's where the setting is the project's.
    let provider: String
    var project: String?
    var modes: [Mode]
    /// The mode picked for the scope. None while a project follows the base setting.
    var selected: String?
    /// The mode of the base setting, which a project follows until it picks one.
    var base: String?
    /// Why nothing can be picked.
    var disabled: String?
}

/// What a paired device does to a thread's row, as the sidebar's row controls and menu do on the Mac.
enum RemoteRowAction: String, Decodable, Equatable {
    /// To the Settled shelf, and back among the active threads.
    case settle, unsettle
    case pin, unpin
    /// Ends a snooze now.
    case wake
    /// Takes the Woke mark off a thread whose snooze ran out.
    case dismissWoke
}

/// A choice in a paired device's Snooze menu: one of the Mac's presets, with the time the thread would wake.
struct RemoteSnoozeOption: Encodable, Equatable {
    let id: String
    let label: String
    let detail: String
}

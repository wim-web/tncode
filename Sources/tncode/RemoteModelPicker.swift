import Foundation

/// The model a paired device names: an account's model, with the effort level and the options chosen for it. The Mac
/// looks each part up among what it offers, so a device never hands it settings of its own.
struct RemoteModelChoice: Codable, Equatable {
    let account: String
    let model: String
    /// Nil runs at the model's default level.
    var level: String?
    var options: [String: ModelOptionValue]?

    init(account: String, model: String, level: String? = nil, options: [String: ModelOptionValue]? = nil) {
        self.account = account
        self.model = model
        self.level = level
        self.options = options
    }

    init(_ settings: ModelSettings) {
        self.init(account: settings.account, model: settings.model, level: settings.thinkingLevel?.rawValue,
                  options: settings.options?.isEmpty == false ? settings.options : nil)
    }
}

/// One thing a paired device does in the model picker.
enum RemoteModelChange: Decodable, Equatable {
    case model(account: String, model: String)
    case level(String)
    case option(id: String, value: ModelOptionValue)
    /// Stars the model, or takes its star away.
    case favorite(account: String, model: String)

    private enum Field: String, CodingKey {
        case kind, account, model, level, id, value
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        switch try fields.decode(String.self, forKey: .kind) {
        case "model":
            self = .model(account: try fields.decode(String.self, forKey: .account), model: try fields.decode(String.self, forKey: .model))
        case "level": self = .level(try fields.decode(String.self, forKey: .level))
        case "option":
            self = .option(id: try fields.decode(String.self, forKey: .id), value: try fields.decode(ModelOptionValue.self, forKey: .value))
        case "favorite":
            self = .favorite(account: try fields.decode(String.self, forKey: .account), model: try fields.decode(String.self, forKey: .model))
        case let kind:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: fields, debugDescription: "Unknown change \(kind).")
        }
    }
}

/// The composer's model picker (`ComposerModelPicker`) as a paired device shows it: the accounts with their models,
/// and what the model chosen now offers. The Mac works all of it out, so the device lays it out and nothing more.
struct RemoteModelPicker: Encodable, Equatable {
    struct Model: Encodable, Equatable {
        let id: String
        let name: String
        /// Why it cannot be chosen.
        var unavailable: String?
        var favorite: Bool?
    }

    struct Provider: Encodable, Equatable {
        /// The account, which a choice names beside the model.
        let id: String
        /// Its name, as the rail and the Account menu give it.
        let title: String
        var logo: String?
        /// The letter on the tile of a provider without a logo.
        var initial: String?
        /// The agent the account belongs to ("claude" or "codex"): an agent's accounts share one button in the rail.
        var family: String?
        /// The agent's own name, for that button.
        var familyTitle: String?
        /// Agents come before Pi's accounts in the rail.
        var agent: Bool?
        /// Why the account cannot run yet. Only the model in use is listed for it then.
        var setup: String?
        let models: [Model]
    }

    struct Level: Encodable, Equatable {
        let id: String
        let label: String
    }

    struct Effort: Encodable, Equatable {
        let levels: [Level]
        let selected: String
        let defaultLevel: String
    }

    struct Choice: Encodable, Equatable {
        let id: String
        let label: String
        var detail: String?
        var isDefault: Bool?
    }

    /// A switch, or a select with its choices.
    struct Option: Encodable, Equatable {
        let id: String
        let label: String
        var detail: String?
        /// A switch's state, or the choice a select runs at.
        var value: ModelOptionValue?
        /// The value as a row shows it.
        let valueLabel: String
        var choices: [Choice]?

        init(_ option: ModelOptions.Option) {
            id = option.id
            label = option.label
            detail = option.descriptor.description
            value = option.value
            valueLabel = option.valueLabel
            choices = option.isSwitch ? nil : option.choices.map {
                Choice(id: $0.id, label: $0.label, detail: $0.detail, isDefault: $0.isDefault ? true : nil)
            }
        }
    }

    struct Tier: Encodable, Equatable {
        let id: String
        let label: String
        var detail: String?
        /// "fast" or "ultrafast": the tiers marked with a lightning bolt.
        var mark: String?
        let value: ModelOptionValue
    }

    struct Speed: Encodable, Equatable {
        /// The option a tier sets.
        let option: String
        let tiers: [Tier]
        let selected: String

        init(_ speed: ModelSpeed) {
            option = speed.optionID
            tiers = speed.tiers.map { Tier(id: $0.id, label: $0.label, detail: $0.detail, mark: $0.mark?.remoteName, value: $0.value) }
            selected = speed.selected.id
        }
    }

    let providers: [Provider]
    /// The model chosen now. A device hands it back to say which model a new thread starts on.
    let choice: RemoteModelChoice
    /// The model's full name, beside the effort heading.
    let name: String
    /// The composer's model button for it.
    let chip: RemoteThreadUpdate.Model
    /// The effort levels, for a model with more than one.
    var effort: Effort?
    /// Thinking on or off, for a model without effort levels.
    var thinking: Option?
    /// The options listed under the effort.
    var options: [Option]?
    var speed: Speed?
    var ultracode: Option?
    /// Why nothing can be chosen now.
    var disabled: String?
}

extension ModelSpeed.Tier.Mark {
    var remoteName: String {
        switch self {
        case .fast: "fast"
        case .ultrafast: "ultrafast"
        }
    }
}

extension ProviderLogo {
    /// The mark as a paired device names it.
    var remoteName: String {
        switch self {
        case .openAI: "openai"
        case .claude: "claude"
        case .anthropic: "anthropic"
        case .gitHub: "github"
        case .openCode: "opencode"
        }
    }
}

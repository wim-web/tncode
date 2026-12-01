import Foundation

/// A value chosen for a model option: a select's choice id or a switch's state.
enum ModelOptionValue: Codable, Hashable {
    case choice(String)
    case flag(Bool)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let flag = try? container.decode(Bool.self) {
            self = .flag(flag)
        } else {
            self = .choice(try container.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .choice(id): try container.encode(id)
        case let .flag(on): try container.encode(on)
        }
    }
}

/// An option an agent offers for a model besides its effort, as its status check lists it: T3 Code's
/// ProviderOptionDescriptor, such as Codex's speed, Claude's Fast Mode or context window, or Copilot's mode.
struct ModelOptionDescriptor: Decodable, Equatable {
    enum Kind: String, Decodable { case select, boolean }
    struct Choice: Decodable, Equatable {
        let id: String
        let label: String
        var description: String? = nil
    }

    let id: String
    let label: String
    let type: Kind
    var description: String? = nil
    var options: [Choice]? = nil
    /// The value the model runs with when none is chosen.
    var currentValue: ModelOptionValue? = nil
}

/// A model's options and the values it runs at, placed as T3 Code's picker places them (ProviderModelPicker's
/// splitTraitControls): the speed in the footer, Ultracode beside it, Thinking in the effort column when the model
/// has no effort levels, and the rest under the effort levels.
struct ModelOptions: Equatable {
    struct Option: Equatable, Identifiable {
        struct Choice: Equatable, Identifiable {
            let id: String
            let label: String
            let detail: String?
            let isDefault: Bool
        }

        let descriptor: ModelOptionDescriptor
        /// The value it runs at: the chosen one if the model offers it, else the model's default. A switch without
        /// either is off.
        let value: ModelOptionValue?

        var id: String { descriptor.id }
        var isSwitch: Bool { descriptor.type == .boolean }
        var isOn: Bool { value == .flag(true) }

        var label: String {
            switch descriptor.id {
            case "serviceTier": String(localized: "Speed")
            case "fastMode": String(localized: "Fast Mode")
            case "ultracode": String(localized: "Ultracode")
            case "thinking": String(localized: "Thinking")
            case "contextWindow": String(localized: "Context window")
            case "cyberAccessProgram": String(localized: "Cyber Access")
            default: descriptor.label
            }
        }

        var choices: [Choice] {
            (descriptor.options ?? []).map { choice in
                Choice(id: choice.id, label: Self.choiceLabel(choice.label), detail: choice.description,
                       isDefault: descriptor.currentValue == .choice(choice.id))
            }
        }

        /// The value as a row shows it: the choice's label, or On or Off.
        var valueLabel: String {
            switch value {
            case let .choice(id): choices.first { $0.id == id }?.label ?? id
            case let .flag(on): on ? String(localized: "On") : String(localized: "Off")
            case nil: ""
            }
        }

        func accepts(_ candidate: ModelOptionValue) -> Bool {
            switch (descriptor.type, candidate) {
            case (.boolean, .flag): true
            case let (.select, .choice(id)): descriptor.options?.contains { $0.id == id } == true
            default: false
            }
        }

        /// The words agents use for these choices, in the app's language; the rest are the agent's own.
        static func choiceLabel(_ label: String) -> String {
            switch label {
            case "Standard": String(localized: "Standard")
            case "Fast": String(localized: "Fast")
            case "Ultrafast": String(localized: "Ultrafast")
            default: label
            }
        }
    }

    let all: [Option]
    let speed: ModelSpeed?
    let ultracode: Option?
    /// Thinking on or off, shown where effort levels go when the model has none, as T3 Code does for Claude Haiku 4.5.
    let thinking: Option?
    let others: [Option]

    static let none = ModelOptions(descriptors: [], chosen: nil, hasEffortLevels: false)

    init(descriptors: [ModelOptionDescriptor], chosen: [String: ModelOptionValue]?, hasEffortLevels: Bool) {
        all = descriptors.map { descriptor in
            let probe = Option(descriptor: descriptor, value: nil)
            let picked = chosen?[descriptor.id].flatMap { probe.accepts($0) ? $0 : nil }
            let fallback = descriptor.currentValue.flatMap { probe.accepts($0) ? $0 : nil }
            return Option(descriptor: descriptor,
                          value: picked ?? fallback ?? (descriptor.type == .boolean ? .flag(false) : nil))
        }
        let speedOption = all.first { $0.id == "serviceTier" && !$0.isSwitch } ?? all.first { $0.id == "fastMode" && $0.isSwitch }
        speed = speedOption.flatMap(ModelSpeed.init)
        ultracode = all.first { $0.id == "ultracode" && $0.isSwitch }
        thinking = hasEffortLevels ? nil : all.first { $0.id == "thinking" && $0.isSwitch }
        let placed = Set([speedOption?.id, ultracode?.id, thinking?.id].compactMap { $0 })
        others = all.filter { !placed.contains($0.id) }
    }
}

/// A model's speeds as the picker's footer lists them, like T3 Code's speed radio group: Codex's service tiers
/// (Standard, then the faster ones it lists), or Standard and Fast for Claude's Fast Mode.
struct ModelSpeed: Equatable {
    struct Tier: Equatable, Identifiable {
        enum Mark { case fast, ultrafast }

        let id: String
        let value: ModelOptionValue
        let label: String
        /// The agent's description of the tier, shown as its tooltip.
        let detail: String?
        /// T3 Code marks the tiers named Fast and Ultrafast with a lightning bolt.
        let mark: Mark?
    }

    /// The option it sets: `serviceTier` or `fastMode`.
    let optionID: String
    let tiers: [Tier]
    /// The tier it runs at.
    let selected: Tier

    init?(_ option: ModelOptions.Option) {
        let tiers: [Tier]
        if option.isSwitch {
            tiers = [
                Tier(id: "standard", value: .flag(false), label: String(localized: "Standard"), detail: nil, mark: nil),
                Tier(id: "fast", value: .flag(true), label: String(localized: "Fast"), detail: nil, mark: .fast),
            ]
        } else {
            tiers = (option.descriptor.options ?? []).map { choice in
                Tier(id: choice.id, value: .choice(choice.id), label: ModelOptions.Option.choiceLabel(choice.label),
                     detail: choice.description,
                     mark: choice.label == "Fast" ? .fast : choice.label == "Ultrafast" ? .ultrafast : nil)
            }
        }
        guard tiers.count > 1 else { return nil }
        optionID = option.id
        self.tiers = tiers
        selected = tiers.first { $0.value == option.value } ?? tiers[0]
    }
}

import Foundation

/// Settings → Providers → Launch arguments: the Pi CLI arguments T3 Code's Pi instances add to `pi --mode rpc`.
/// tncode runs Pi itself, so the worker reads them with Pi's own parser. Checked here as T3 Code's
/// `resolvePiLaunchArgs` checks them, with the model, its effort and the session left to tncode.
enum PiLaunchArguments {
    enum Problem: Error, Equatable {
        case controlled(String)
        case needsValue(String)
        case unsupported(String)
        case positional(String?)

        var message: String {
            switch self {
            case .controlled(let argument):
                String(localized: "Pi launch argument '\(argument)' is controlled by tncode and cannot be overridden.")
            case .needsValue(let argument): String(localized: "Pi launch argument '\(argument)' requires a value.")
            case .unsupported(let argument):
                String(localized: "Pi launch argument '\(argument)' is not supported by tncode.")
            case .positional(let argument?):
                String(localized: "Pi launch arguments cannot include positional prompt '\(argument)'.")
            case .positional(nil): String(localized: "Pi launch arguments cannot include positional prompts.")
            }
        }
    }

    /// T3 Code's reserved arguments, and the ones tncode sets from the thread's model and effort.
    private static let controlled: Set<String> = [
        "--continue", "-c", "--export", "--fork", "--help", "-h", "--list-models", "--mode", "--no-session",
        "--print", "-p", "--resume", "-r", "--session", "--session-id", "--version", "-v",
        "--provider", "--model", "--models", "--api-key", "--thinking", "--session-dir", "--name", "-n",
    ]
    private static let withValues: Set<String> = [
        "--append-system-prompt", "--exclude-tools", "-xt", "--extension", "-e", "--prompt-template", "--skill",
        "--system-prompt", "--theme", "--tools", "-t", "--tui-mode", "--use-theme",
    ]
    private static let withoutValues: Set<String> = [
        "--approve", "-a", "--no-approve", "-na", "--no-builtin-tools", "-nbt", "--no-context-files", "-nc",
        "--no-extensions", "-ne", "--no-prompt-templates", "-np", "--no-skills", "-ns", "--no-themes",
        "--no-tools", "-nt", "--offline", "--verbose",
    ]

    /// The arguments to send, or why they cannot be used.
    static func resolve(_ text: String) -> Result<[String], Problem> {
        // Pi reads `--name=value` as an extension flag, so only its own options are split.
        let arguments = tokenize(text).flatMap { argument -> [String] in
            guard let equals = argument.firstIndex(of: "="), equals != argument.startIndex,
                  withValues.contains(String(argument[..<equals])) || controlled.contains(String(argument[..<equals]))
            else { return [argument] }
            return [String(argument[..<equals]), String(argument[argument.index(after: equals)...])]
        }
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            if controlled.contains(argument) { return .failure(.controlled(argument)) }
            if argument == "--" { return .failure(.positional(nil)) }
            if withValues.contains(argument) {
                guard index + 1 < arguments.count else { return .failure(.needsValue(argument)) }
                index += 2
                continue
            }
            if withoutValues.contains(argument) || (argument.hasPrefix("--") && argument.contains("=")) {
                index += 1
                continue
            }
            if argument.hasPrefix("--") {
                // An extension's flag may take the next word as its value.
                if index + 1 < arguments.count, !arguments[index + 1].hasPrefix("-"), !arguments[index + 1].hasPrefix("@") {
                    index += 1
                }
                index += 1
                continue
            }
            if argument.hasPrefix("-") { return .failure(.unsupported(argument)) }
            return .failure(.positional(argument))
        }
        return .success(arguments)
    }

    /// T3 Code's `tokenizeCliArgs`: words split on spaces, with shell quotes and backslash escapes.
    static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var quoted = false
        let characters = Array(text)
        var index = 0
        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if let open = quote {
                if character == open {
                    quote = nil
                    quoted = true
                } else if character == "\\", open == "\"", let next, ["\"", "\\", "$", "`"].contains(next) {
                    current.append(next)
                    index += 1
                } else {
                    current.append(character)
                }
            } else if character == "'" || character == "\"" {
                quote = character
                quoted = true
            } else if [" ", "\t", "\n", "\r", "\u{0C}", "\u{0B}"].contains(character) {
                if !current.isEmpty || quoted {
                    tokens.append(current)
                    current = ""
                    quoted = false
                }
            } else if character == "\\", let next, next.isWhitespace || next == "'" || next == "\"" {
                current.append(next)
                index += 1
            } else {
                current.append(character)
            }
            index += 1
        }
        if !current.isEmpty || quoted { tokens.append(current) }
        return tokens
    }
}

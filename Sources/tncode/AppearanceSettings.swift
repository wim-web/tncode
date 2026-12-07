import AppKit
import Combine

enum DiffPreferences {
    static let pullRequestLinksOpenInApp = "pullRequestLinksOpenInApp"
    static let wordWrap = "wordWrap"
    static let ignoreWhitespace = "diffIgnoreWhitespace"
    static let defaultWordWrap = true
    static let defaultIgnoreWhitespace = true
}

enum AppColorScheme: String, CaseIterable {
    case system, light, dark

    @MainActor
    func apply(to application: NSApplication) {
        switch self {
        case .system: application.appearance = nil
        case .light: application.appearance = NSAppearance(named: .aqua)
        case .dark: application.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

enum ChatWidth: String, CaseIterable {
    case comfortable, wide, full
}

@MainActor
final class AppearanceSettings: ObservableObject {
    private let defaults: UserDefaults?
    private static let colorSchemeKey = "appearance.colorScheme"
    private static let chatWidthKey = "appearance.chatWidth"
    private static let lightThemeKey = "appearance.lightTheme"
    private static let darkThemeKey = "appearance.darkTheme"
    private static let fontSmoothingKey = "appearance.fontSmoothing"
    /// T3 Code keeps "Separate fonts" in the device's local storage, outside the restorable settings.
    private static let separateFontsKey = "appearance.typographyAdvanced"
    private static let typographyKeys = (
        sans: "appearance.fontFamilySans", composer: "appearance.fontFamilyComposer",
        code: "appearance.fontFamilyCode", terminal: "appearance.fontFamilyTerminal",
        interfaceSize: "appearance.fontSizeInterface", promptSize: "appearance.fontSizePrompt",
        codeSize: "appearance.fontSizeCode", terminalSize: "appearance.fontSizeTerminal")

    @Published var colorScheme: AppColorScheme {
        didSet { defaults?.set(colorScheme.rawValue, forKey: Self.colorSchemeKey) }
    }

    @Published var chatWidth: ChatWidth {
        didSet { defaults?.set(chatWidth.rawValue, forKey: Self.chatWidthKey) }
    }

    /// Theme used while the app is light; chosen separately from the dark theme, as in T3 Code.
    @Published var lightTheme: T3ThemeID {
        didSet { defaults?.set(lightTheme.rawValue, forKey: Self.lightThemeKey) }
    }

    @Published var darkTheme: T3ThemeID {
        didSet { defaults?.set(darkTheme.rawValue, forKey: Self.darkThemeKey) }
    }

    var themes: T3ThemeChoice { T3ThemeChoice(light: lightTheme, dark: darkTheme) }

    /// Settings → Appearance → Typography.
    @Published var typography: T3Typography {
        didSet { saveTypography() }
    }

    /// Thinner grayscale text (T3 Code's default), from the next launch.
    @Published var fontSmoothing: Bool {
        didSet {
            defaults?.set(fontSmoothing, forKey: Self.fontSmoothingKey)
            FontSmoothing.apply(fontSmoothing, to: defaults)
        }
    }

    /// Interface → Advanced → Environment identification.
    @Published var environmentIdentification: EnvironmentIdentification {
        didSet { defaults?.set(environmentIdentification.rawValue, forKey: EnvironmentIdentification.storageKey) }
    }

    let stage: AppEdition.Stage

    var identification: EnvironmentIdentificationDisplay { environmentIdentification.display(for: stage) }

    init(defaults: UserDefaults?, stage: AppEdition.Stage = AppEdition.current.stage) {
        self.defaults = defaults
        self.stage = stage
        environmentIdentification = defaults?.string(forKey: EnvironmentIdentification.storageKey)
            .flatMap(EnvironmentIdentification.init(rawValue:)) ?? .defaultValue
        colorScheme = defaults?.string(forKey: Self.colorSchemeKey).flatMap(AppColorScheme.init(rawValue:)) ?? .system
        chatWidth = defaults?.string(forKey: Self.chatWidthKey).flatMap(ChatWidth.init(rawValue:)) ?? .comfortable
        lightTheme = defaults?.string(forKey: Self.lightThemeKey).flatMap(T3ThemeID.init(rawValue:)) ?? .t3Code
        darkTheme = defaults?.string(forKey: Self.darkThemeKey).flatMap(T3ThemeID.init(rawValue:)) ?? .t3Code
        typography = Self.loadTypography(from: defaults)
        fontSmoothing = defaults?.object(forKey: Self.fontSmoothingKey) as? Bool ?? true
        FontSmoothing.apply(fontSmoothing, to: defaults)
        countChanges(as: "AppearanceSettings change")
    }

    /// Families are strings; a size outside its range falls back to the default, as T3 Code's schema does.
    private static func loadTypography(from defaults: UserDefaults?) -> T3Typography {
        let keys = typographyKeys
        func family(_ key: String) -> String { defaults?.string(forKey: key) ?? "" }
        func size(_ key: String, in range: ClosedRange<Int>, default value: Int) -> Int {
            guard let stored = defaults?.object(forKey: key) as? Int, range.contains(stored) else { return value }
            return stored
        }
        return T3Typography(
            sans: family(keys.sans), composer: family(keys.composer), code: family(keys.code),
            terminal: family(keys.terminal),
            interfaceSize: size(keys.interfaceSize, in: T3Typography.interfaceSizes, default: T3Typography.defaultInterfaceSize),
            promptSize: size(keys.promptSize, in: T3Typography.promptSizes, default: T3Typography.defaultPromptSize),
            codeSize: size(keys.codeSize, in: T3Typography.codeSizes, default: T3Typography.defaultCodeSize),
            terminalSize: size(keys.terminalSize, in: T3Typography.terminalSizes, default: T3Typography.defaultTerminalSize),
            separate: defaults?.bool(forKey: separateFontsKey) ?? false)
    }

    private func saveTypography() {
        guard let defaults else { return }
        let keys = Self.typographyKeys
        defaults.set(typography.sans, forKey: keys.sans)
        defaults.set(typography.composer, forKey: keys.composer)
        defaults.set(typography.code, forKey: keys.code)
        defaults.set(typography.terminal, forKey: keys.terminal)
        defaults.set(typography.interfaceSize, forKey: keys.interfaceSize)
        defaults.set(typography.promptSize, forKey: keys.promptSize)
        defaults.set(typography.codeSize, forKey: keys.codeSize)
        defaults.set(typography.terminalSize, forKey: keys.terminalSize)
        defaults.set(typography.separate, forKey: Self.separateFontsKey)
    }

    private struct DefaultSetting {
        let name: () -> String
        let isChanged: (AppearanceSettings) -> Bool
        let reset: (AppearanceSettings) -> Void
    }

    private static let defaultSettings: [DefaultSetting] = [
        .init(name: { String(localized: "Color scheme") },
              isChanged: { $0.colorScheme != .system },
              reset: { $0.colorScheme = .system }),
        .init(name: { String(localized: "Chat width") },
              isChanged: { $0.chatWidth != .comfortable },
              reset: { $0.chatWidth = .comfortable }),
        .init(name: { String(localized: "Theme") },
              isChanged: { $0.themes != T3ThemeChoice() },
              reset: {
                  $0.lightTheme = .t3Code
                  $0.darkTheme = .t3Code
              }),
        .init(name: { String(localized: "Environment identification") },
              isChanged: { $0.environmentIdentification != .defaultValue },
              reset: { $0.environmentIdentification = .defaultValue }),
        // SettingsPanels.logic.ts getChangedTypographySettingLabels: each font with its size.
        .init(name: { String(localized: "Interface font") },
              isChanged: { !$0.typography.isDefault(.interface) },
              reset: { $0.typography.reset(.interface) }),
        .init(name: { String(localized: "Prompt font") },
              isChanged: { !$0.typography.isDefault(.prompt) },
              reset: { $0.typography.reset(.prompt) }),
        .init(name: { String(localized: "Code font") },
              isChanged: { !$0.typography.isDefault(.code) },
              reset: { $0.typography.reset(.code) }),
        .init(name: { String(localized: "Terminal font") },
              isChanged: { !$0.typography.isDefault(.terminal) },
              reset: { $0.typography.reset(.terminal) }),
    ]

    var changedSettingNames: [String] {
        Self.defaultSettings.compactMap { $0.isChanged(self) ? $0.name() : nil }
    }

    func restoreDefaults() {
        for setting in Self.defaultSettings where setting.isChanged(self) {
            setting.reset(self)
        }
    }
}

/// Interface language, applied through the app's AppleLanguages preference on the next launch.
enum AppLanguage: String, CaseIterable {
    case system, english = "en", japanese = "ja"

    static let key = "tncodeLanguage"

    /// Language names stay in their own language, as in T3 Code's language picker.
    var title: String {
        switch self {
        case .system: String(localized: "System default")
        case .english: "English"
        case .japanese: "日本語"
        }
    }

    static var selected: AppLanguage {
        UserDefaults.standard.string(forKey: key).flatMap(AppLanguage.init(rawValue:)) ?? .system
    }

    /// The localization this process is showing.
    static var running: String { Bundle.main.preferredLocalizations.first ?? "en" }

    func select() {
        let defaults = UserDefaults.standard
        defaults.set(rawValue, forKey: Self.key)
        if self == .system {
            defaults.removeObject(forKey: "AppleLanguages")
        } else {
            defaults.set([rawValue], forKey: "AppleLanguages")
        }
    }

    /// Whether the running process shows this choice already.
    var isRunning: Bool {
        switch self {
        case .system:
            let preferred = Locale.preferredLanguages.first.map { Locale(identifier: $0).language.languageCode?.identifier ?? $0 }
            return preferred.map { $0 == Self.running || (!["en", "ja"].contains($0) && Self.running == "en") } ?? true
        case .english, .japanese: return rawValue == Self.running
        }
    }

    @MainActor
    static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }
}

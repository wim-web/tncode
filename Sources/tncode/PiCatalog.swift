import Foundation

/// The providers the bundled Pi can use, from pi-catalog.mjs: their names, whether each signs in or takes an API
/// key, the model Pi starts each on, and their models with effort levels. Settings › Providers offers every one of
/// them, so a provider Pi adds needs no change in the app. The workspace keeps the last copy, so names and models
/// are there at launch before the sidecar answers.
struct PiCatalog: Codable, Equatable, Sendable {
    struct Model: Codable, Equatable, Sendable {
        let id: String
        let name: String
        var levels: [String]?
        var images: Bool?
    }

    struct SignIn: Codable, Equatable, Sendable {
        let name: String
    }

    struct APIKey: Codable, Equatable, Sendable {
        let name: String
        /// Pi's entry asks for one secret, so the app's key field takes it. Otherwise Pi's own questions run.
        let keyOnly: Bool
    }

    struct Entry: Codable, Equatable, Sendable, Identifiable {
        let id: String
        let name: String
        var oauth: SignIn?
        var apiKey: APIKey?
        var defaultModel: String?
        var models: [Model]
    }

    let providers: [Entry]
    private let index: [String: Int]

    init(providers: [Entry]) {
        // Only IDs a provider instance can carry.
        let providers = providers.filter { Provider.piSignIn($0.id) != nil }
        self.providers = providers
        index = Dictionary(providers.enumerated().map { ($1.id, $0) }) { first, _ in first }
    }

    private enum CodingKeys: CodingKey { case providers }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        // A provider this version cannot read is left out, not the whole catalog.
        let entries = try fields.decode([Lenient<Entry>].self, forKey: .providers).compactMap(\.value)
        self.init(providers: entries)
    }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(providers, forKey: .providers)
    }

    static func == (lhs: PiCatalog, rhs: PiCatalog) -> Bool { lhs.providers == rhs.providers }

    func provider(_ id: String) -> Entry? { index[id].map { providers[$0] } }

    /// The instances each Pi provider offers: its sign-in and its API key. ChatGPT's second sign-in, which reached
    /// OpenAI's API, stays retired.
    var signIns: [Provider] {
        providers.compactMap { $0.oauth == nil ? nil : Provider.piSignIn($0.id) }.filter { !$0.isRetired }
    }
    var apiKeys: [Provider] { providers.compactMap { $0.apiKey == nil ? nil : Provider.piAPIKey($0.id) } }

    /// The models and effort levels of every instance, keyed as the model pickers look them up.
    var routes: [(provider: Provider, entry: Entry)] {
        providers.flatMap { entry in
            [entry.oauth == nil ? nil : Provider.piSignIn(entry.id), entry.apiKey == nil ? nil : Provider.piAPIKey(entry.id)]
                .compactMap { $0.map { (provider: $0, entry: entry) } }
        }
    }

    /// The catalog the app is using. Provider names and default models read it from anywhere.
    static var current: PiCatalog {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stored = PiCatalog(providers: [])
}

/// pi-catalog.mjs's one answer.
struct PiCatalogEvent: Decodable {
    let providers: [PiCatalog.Entry]?
    let error: String?

    private enum CodingKeys: CodingKey { case providers, error }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        providers = try fields.decodeIfPresent([Lenient<PiCatalog.Entry>].self, forKey: .providers)?.compactMap(\.value)
        error = try fields.decodeIfPresent(String.self, forKey: .error)
    }
}

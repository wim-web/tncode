import AppKit
import Combine
import Foundation

struct ProviderLoginPrompt: Decodable, Equatable, Identifiable {
    enum Kind: String, Decodable { case text, secret, manual_code, select }
    struct Option: Decodable, Equatable, Identifiable {
        let id: String
        let label: String
    }
    let id: Int
    let kind: Kind
    let message: String
    let placeholder: String?
    let options: [Option]?
}

/// A note Pi shows during sign-in or API key entry, such as where Amazon Bedrock reads AWS credentials.
struct ProviderLoginInfo: Decodable, Equatable {
    struct Link: Decodable, Equatable {
        let url: URL
        let label: String?
    }
    let message: String
    let links: [Link]?
}

enum ProviderLoginEvent: Decodable {
    case browser(String), device(String, String), prompt(ProviderLoginPrompt), dismissPrompt(Int)
    case info(ProviderLoginInfo), credential(PiAPIKeyCredential)
    case progress, complete, error(String?)

    private enum Field: CodingKey { case step, url, code, id, message }
    private enum Step: String, Decodable {
        case browser, device, prompt, dismissPrompt, info, credential, progress, complete, error
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: Field.self)
        switch try fields.decode(Step.self, forKey: .step) {
        case .browser: self = .browser(try fields.decode(String.self, forKey: .url))
        case .device: self = .device(try fields.decode(String.self, forKey: .url), try fields.decode(String.self, forKey: .code))
        case .prompt: self = .prompt(try ProviderLoginPrompt(from: decoder))
        case .dismissPrompt: self = .dismissPrompt(try fields.decode(Int.self, forKey: .id))
        case .info:
            let info = try ProviderLoginInfo(from: decoder)
            // Only web pages open from a note.
            self = .info(ProviderLoginInfo(message: info.message, links: info.links?.filter { $0.url.scheme == "https" }))
        case .credential: self = .credential(try PiAPIKeyCredential(from: decoder))
        case .progress: self = .progress
        case .complete: self = .complete
        case .error: self = .error(try fields.decodeIfPresent(String.self, forKey: .message))
        }
    }
}

@MainActor
final class ProviderSignIn: ObservableObject {
    struct Instructions {
        var url: URL?
        var deviceCode: String?
        var prompt: ProviderLoginPrompt?
        var notes: [ProviderLoginInfo] = []
    }

    private struct Start: Encodable {
        let type = "login"
        let provider: String
        var method: String?
        var auth: String?
    }
    private struct Answer: Encodable {
        let type = "answer"
        let id: Int
        let value: String
    }

    typealias Helper = PiJSONProcess<ProviderLoginEvent>
    private let makeHelper: @MainActor (URL) throws -> Helper
    private let openBrowser: (URL) -> Bool
    private var helper: Helper?
    @Published private(set) var instructions: Instructions?
    @Published private(set) var error: String?

    init(makeHelper: @escaping @MainActor (URL) throws -> Helper = { directory in
             try Helper(config: directory, cwd: directory.path, loginDirectory: directory, script: "login.mjs")
         }, openBrowser: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.makeHelper = makeHelper
        self.openBrowser = openBrowser
        countChanges(as: "ProviderSignIn change")
    }

    func start(_ provider: Provider, logins: PiSavedLogins, useCode: Bool = false,
               completed: @escaping (ModelSettings) -> Void) {
        guard let id = provider.piProviderID else { return }
        launch(Start(provider: id, method: useCode ? "code" : "browser"), logins: logins) {
            guard let profile = logins.profiles().first(where: { $0.provider == provider }) else {
                return String(localized: "Could not read the newly saved account. Try again.")
            }
            completed(profile)
            return nil
        }
    }

    /// Runs Pi's own API-key questions for a provider whose entry asks more than a key, such as Amazon Bedrock's
    /// method and AWS profile. What Pi returns goes to `completed` for the Keychain.
    func startAPIKey(_ provider: Provider, logins: PiSavedLogins, completed: @escaping (PiAPIKeyCredential) throws -> Void) {
        guard let id = provider.piAPIKeyProviderID else { return }
        launch(Start(provider: id, auth: "apiKey"), logins: logins) { [weak self] in
            guard let credential = self?.credential else {
                return String(localized: "Couldn’t complete sign-in. Try again.")
            }
            do {
                try completed(credential)
                return nil
            } catch {
                return error.localizedDescription
            }
        }
    }

    private var credential: PiAPIKeyCredential?

    /// Starts login.mjs. `completed` runs when it finishes and returns an error to show, if any.
    private func launch(_ command: Start, logins: PiSavedLogins, completed: @escaping () -> String?) {
        guard helper == nil else { return }
        error = nil
        credential = nil
        do {
            let helper = try makeHelper(logins.directory)
            self.helper = helper
            instructions = Instructions()
            helper.onClose = { [weak self, weak helper] in
                guard let self, let helper, self.helper === helper else { return }
                finish(error: String(localized: "Sign-in ended before it finished. Try again."))
            }
            helper.onEvent = { [weak self, weak helper] event in
                guard let self, let helper, self.helper === helper else { return }
                switch event {
                case let .browser(url): showBrowser(url, code: nil)
                case let .device(url, code): showBrowser(url, code: code)
                case let .prompt(prompt): instructions?.prompt = prompt
                case let .dismissPrompt(id):
                    if instructions?.prompt?.id == id { instructions?.prompt = nil }
                case let .info(note): instructions?.notes.append(note)
                case let .credential(credential): self.credential = credential
                case .progress: break
                case .complete:
                    let failure = completed()
                    finish(error: failure)
                case .error(let message):
                    let description = switch message {
                    case "callback_unavailable": String(localized: "The browser callback is busy. Close the other sign-in and try again.")
                    case "credential_store_failed": String(localized: "Couldn’t save this account. Check write access to your account settings and try again.")
                    default: String(localized: "Couldn’t complete sign-in. Try again.")
                    }
                    finish(error: description)
                }
            }
            try helper.send(command)
        } catch {
            finish(error: String(localized: "Could not start sign-in. Check the app installation and try again."))
        }
    }

    private func showBrowser(_ address: String, code: String?) {
        guard let url = URL(string: address), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            finish(error: String(localized: "The service returned an invalid sign-in address."))
            return
        }
        let alreadyOpened = instructions?.url == url
        instructions?.url = url
        instructions?.deviceCode = code
        if !alreadyOpened { reopenBrowser() }
    }

    func reopenBrowser() {
        guard let url = instructions?.url else { return }
        error = openBrowser(url) ? nil : String(localized: "Could not open the browser. Try opening the sign-in page again.")
    }

    func answer(_ prompt: ProviderLoginPrompt, with value: String) {
        guard let helper, instructions?.prompt == prompt else { return }
        do {
            try helper.send(Answer(id: prompt.id, value: value))
            instructions?.prompt = nil
        } catch {
            finish(error: String(localized: "Sign-in ended before it finished. Try again."))
        }
    }

    func cancel() {
        if let helper { try? helper.send(["type": "cancel"]) }
        finish()
    }

    private func finish(error: String? = nil) {
        helper?.close()
        helper = nil
        instructions = nil
        credential = nil
        self.error = error
    }
}

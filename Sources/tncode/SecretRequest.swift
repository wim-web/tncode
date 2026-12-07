import AppKit
import Darwin
import SwiftUI

/// What request_secret on tncode's MCP server asks for: T3 Code's secret card with `delivery: "file"`. It arrives as an
/// agent question so it waits, parks and ends like one, but the card writes its values to files instead of sending
/// them to the agent.
struct SecretRequest: Decodable, Equatable {
    struct Field: Decodable, Equatable {
        let name: String
        let label: String
        var placeholder: String? = nil
        var secret = true

        private enum Key: String, CodingKey { case name, label, placeholder, secret }

        init(name: String, label: String, placeholder: String? = nil, secret: Bool = true) {
            self.name = name
            self.label = label
            self.placeholder = placeholder
            self.secret = secret
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            name = try fields.decode(String.self, forKey: .name)
            label = try fields.decode(String.self, forKey: .label)
            placeholder = try fields.decodeIfPresent(String.self, forKey: .placeholder)
            secret = try fields.decodeIfPresent(Bool.self, forKey: .secret) ?? true
        }
    }

    /// One input on the card: a request without fields has a single masked one named by the card's label.
    struct Input: Identifiable, Equatable {
        let id: String
        let label: String
        let placeholder: String
        let secret: Bool
    }

    let label: String
    let reason: String
    var placeholder: String? = nil
    /// The sign-in or setup page the card opens. Anything but http(s) is left out.
    var url: URL? = nil
    var fields: [Field]? = nil

    private enum Key: String, CodingKey { case label, reason, placeholder, url, fields }

    init(label: String, reason: String, placeholder: String? = nil, url: URL? = nil, fields: [Field]? = nil) {
        self.label = label
        self.reason = reason
        self.placeholder = placeholder
        self.url = url
        self.fields = fields
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: Key.self)
        label = try values.decode(String.self, forKey: .label)
        reason = try values.decode(String.self, forKey: .reason)
        placeholder = try values.decodeIfPresent(String.self, forKey: .placeholder)
        url = try values.decodeIfPresent(String.self, forKey: .url).flatMap(Self.pageURL)
        let fields = try values.decodeIfPresent([Field].self, forKey: .fields)
        if let fields, fields.isEmpty || Set(fields.map(\.name)).count != fields.count {
            throw DecodingError.dataCorruptedError(forKey: .fields, in: values, debugDescription: "Fields need distinct names.")
        }
        self.fields = fields
    }

    private static func pageURL(_ text: String) -> URL? {
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host?.isEmpty == false else { return nil }
        return url
    }

    var inputs: [Input] {
        guard let fields else {
            return [Input(id: "", label: label, placeholder: placeholder ?? String(localized: "Paste the secret"), secret: true)]
        }
        return fields.map { Input(id: $0.name, label: $0.label, placeholder: $0.placeholder ?? "", secret: $0.secret) }
    }

    /// The values to save in input order, trimmed, or nil while one is empty.
    func answer(_ values: [String: String]) -> [String]? {
        let answer = inputs.map { (values[$0.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        return answer.contains(where: \.isEmpty) ? nil : answer
    }

    /// T3 Code's secretRequestPrivacyNote for a file request.
    var privacyNote: String {
        fields == nil
            ? String(localized: "Kept out of chat, in a private file this agent's commands can read for 24 hours")
            : String(localized: "Kept out of chat, in private files this agent's commands can read for 24 hours")
    }
}

/// The files secret cards write: each value alone in an owner-only file in an owner-only folder, read by the
/// agent's commands. Like T3 Code, a file is removed 24 hours after it was written.
struct SecretFiles {
    static let lifetime: TimeInterval = 24 * 60 * 60
    let directory: URL

    /// Writes each value to a new file and returns their paths in the same order. Nothing is left on failure.
    func write(_ values: [String]) throws -> [String] {
        try prepareDirectory()
        var written: [String] = []
        do {
            for value in values {
                let name = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
                let path = directory.appendingPathComponent(name).path
                let descriptor = Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                written.append(path)
                defer { Darwin.close(descriptor) }
                let bytes = Array(value.utf8)
                var offset = 0
                while offset < bytes.count {
                    let count = bytes[offset...].withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    offset += count
                }
            }
        } catch {
            for path in written { unlink(path) }
            throw error
        }
        return written
    }

    /// Removes the files written more than a day before `now`.
    func sweep(now: Date = Date()) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for name in names where name.count == 32 && name.allSatisfy(\.isHexDigit) {
            let path = directory.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            let written = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            if now.timeIntervalSince(written) > Self.lifetime { unlink(path) }
        }
    }

    private func prepareDirectory() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else {
            throw WorkspaceError("The secrets folder is not a folder you own.")
        }
        guard chmod(directory.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}

/// T3 Code's SecretRequestCard: the label and reason, an optional sign-in page, the inputs, and a note on where the
/// value goes.
struct SecretRequestCard: View {
    let request: SecretRequest
    let submitting: Bool
    let error: String?
    let save: ([String]) -> Void
    let decline: () -> Void
    @State private var values: [String: String] = [:]
    @State private var revealed: Set<String> = []
    @FocusState private var focused: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes

    var body: some View {
        let _ = DiagnosticActivity.shared.count("SecretRequestCard.body")
        let palette = T3Palette(colorScheme, t3Themes)
        let inputs = request.inputs
        let multiple = request.fields != nil
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: request.label)
                    .t3Font(size: 14, weight: .medium)
                    .foregroundStyle(palette.foreground)
                if !request.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // The card is a row of the transcript's lazy stack: SelectableTranscriptText says why its
                    // selectable text is not a `Text`.
                    SelectableTranscriptText(AttributedString(request.reason), color: palette.mutedForeground, size: 14)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(Text(verbatim: request.reason))
                }
            }
            if let url = request.url {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        HStack(spacing: 6) {
                            Text("Open \(url.host ?? url.absoluteString)")
                            LucideIcon(.externalLink, size: 14)
                        }
                    }
                    .buttonStyle(T3ButtonStyle(kind: .outline))
                    .accessibilityIdentifier("secret-request-open-page")
                    SelectableTranscriptText(AttributedString(url.absoluteString), color: palette.mutedForeground, size: 12,
                                             monospaced: true)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(Text(verbatim: url.absoluteString))
                }
            }
            if multiple {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(inputs) { input in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: input.label)
                                .t3Font(size: 12, weight: .medium)
                                .foregroundStyle(palette.mutedForeground)
                            field(input, palette: palette)
                        }
                    }
                }
            } else if let input = inputs.first {
                HStack(spacing: 8) {
                    field(input, palette: palette)
                    saveButton
                }
            }
            if let error {
                Text(verbatim: error)
                    .t3Font(size: 12)
                    .foregroundStyle(palette.destructive)
                    .accessibilityIdentifier("secret-request-error")
            }
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    LucideIcon(.shieldCheck, size: 14).accessibilityHidden(true)
                    Text(verbatim: request.privacyNote).fixedSize(horizontal: false, vertical: true)
                }
                .t3Font(size: 12)
                .foregroundStyle(palette.mutedForeground)
                Spacer(minLength: 8)
                Button(action: decline) {
                    Text("Decline").t3Font(size: 12, weight: .medium)
                }
                .buttonStyle(T3ChipButtonStyle(height: 24, foreground: palette.mutedForeground))
                .disabled(submitting)
                .accessibilityIdentifier("secret-request-decline")
                if multiple { saveButton }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.border.opacity(0.6)) }
        .onAppear { focused = inputs.first?.id }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("secret-request")
    }

    private var saveButton: some View {
        let _ = DiagnosticActivity.shared.count("SecretRequestCard.saveButton")
        return Button("Save securely", action: submit)
            .buttonStyle(T3ButtonStyle(kind: .primary, height: 32))
            .disabled(submitting || request.answer(values) == nil)
            .accessibilityIdentifier("secret-request-save")
    }

    /// Return saves once every input has a value, and otherwise moves to the first empty one.
    private func submit() {
        guard !submitting else { return }
        if let answer = request.answer(values) {
            save(answer)
        } else {
            focused = request.inputs.first { (values[$0.id] ?? "").trimmingCharacters(in: .whitespaces).isEmpty }?.id
        }
    }

    private func field(_ input: SecretRequest.Input, palette: T3Palette) -> some View {
        let _ = DiagnosticActivity.shared.count("SecretRequestCard.field")
        let text = Binding(get: { values[input.id] ?? "" }, set: { values[input.id] = $0 })
        let masked = input.secret && !revealed.contains(input.id)
        let prompt = input.placeholder.isEmpty ? nil : Text(verbatim: input.placeholder)
        return HStack(spacing: 4) {
            Group {
                if masked {
                    SecureField(text: text, prompt: prompt) { Text(verbatim: input.label) }
                } else {
                    TextField(text: text, prompt: prompt) { Text(verbatim: input.label) }
                        .autocorrectionDisabled()
                }
            }
            .textFieldStyle(.plain)
            .t3Font(size: 14)
            .foregroundStyle(palette.foreground)
            .focused($focused, equals: input.id)
            .onSubmit(submit)
            .disabled(submitting)
            .accessibilityLabel(Text(verbatim: input.label))
            .accessibilityIdentifier("secret-request-input-\(input.id)")
            if input.secret {
                Button {
                    if revealed.remove(input.id) == nil { revealed.insert(input.id) }
                    focused = input.id
                } label: {
                    LucideIcon(masked ? .eye : .eyeOff, size: 14)
                }
                .buttonStyle(T3IconButtonStyle(size: 24))
                .disabled(submitting)
                .accessibilityLabel(Text("Show \(input.label)"))
                .accessibilityAddTraits(masked ? [] : .isSelected)
            }
        }
        .padding(.leading, 10)
        .padding(.trailing, input.secret ? 4 : 10)
        .frame(height: 32)
        .background(palette.fieldFill, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(error == nil ? palette.input : palette.destructive) }
    }
}

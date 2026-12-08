import AppKit
import SwiftUI

/// A chat link to a file on this Mac, as in `[Foo.swift](/Users/…/Foo.swift:42)`, `[Foo.swift](file:///Users/…/Foo.swift)`
/// or an inline `Sources/Foo.swift:42` (T3 Code's file link chips, from markdownLinks.ts). A file in the thread's
/// workspace opens in the Files panel at its line, as T3 Code opens it in the right panel; a ⌘-click, and any
/// other file or an app bundle, opens in the default app.
enum ChatFileLink {
    /// The file a link names, and the line it points at.
    struct Target: Equatable {
        let path: String
        var line: Int? = nil
    }

    /// How links find files on disk.
    struct Disk {
        var exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
        /// A regular file, following links.
        var isFile: (String) -> Bool = { path in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && !directory.boolValue
        }
        var home: String = NSHomeDirectory()
    }

    private static let positionSuffix = #/:([0-9]+)(?::[0-9]+|-[0-9]+)?$/#
    private static let hashPosition = #/^L([0-9]+)(?:C[0-9]+|-L?[0-9]+)?$/#.ignoresCase()
    private static let inlinePosition = #/(?::([0-9]+)(?::[0-9]+|-[0-9]+)?|#[Ll]([0-9]+)(?:[Cc][0-9]+|-[Ll]?[0-9]+)?)$/#
    /// `Foo.swift:42` parses as a URL with the scheme `Foo.swift`.
    private static let schemeShapedFile = #/^[^/:#?]+\.[A-Za-z0-9_-]+:[0-9]+(?::[0-9]+|-[0-9]+)?$/#

    /// The file a link's URL names, or nil for any other link. `directory` is the thread's folder, which a relative
    /// path is read against. An absolute path counts whether or not its file exists; a relative one only when it does.
    /// A `:line`, `:line:column` or `:from-to` suffix is dropped when the path with it does not exist but the path
    /// without it does, and a `#L42` fragment names the line as well.
    static func target(_ url: URL, directory: String? = nil, disk: Disk = Disk()) -> Target? {
        var raw: String
        var fragment = url.fragment
        if url.isFileURL {
            raw = url.path
        } else if url.scheme == nil, url.host == nil {
            raw = url.path
        } else if url.host == nil, let text = url.absoluteString.removingPercentEncoding,
                  text.wholeMatch(of: schemeShapedFile) != nil {
            raw = text
            fragment = nil
        } else {
            return nil
        }
        guard !raw.isEmpty else { return nil }
        var line = fragment.flatMap { $0.wholeMatch(of: hashPosition) }.flatMap { Int($0.1) }
        let absolute = raw.hasPrefix("/")
        guard var path = absolutePath(raw, directory: directory, disk: disk) else { return nil }
        if !disk.exists(path), let suffix = path.firstMatch(of: positionSuffix) {
            let file = String(path[..<suffix.range.lowerBound])
            if disk.exists(file) {
                path = file
                line = line ?? Int(suffix.1)
            }
        }
        guard absolute || url.isFileURL || disk.exists(path) else { return nil }
        return Target(path: path, line: line)
    }

    private static func absolutePath(_ raw: String, directory: String?, disk: Disk) -> String? {
        if raw.hasPrefix("/") { return raw }
        if raw == "~" || raw.hasPrefix("~/") { return disk.home + raw.dropFirst() }
        guard let directory else { return nil }
        return URL(fileURLWithPath: directory).appendingPathComponent(raw).standardizedFileURL.path
    }

    /// The `file:` URL for a link to an absolute path; any other link as it is.
    /// Markdown leaves such a link without a scheme, and macOS has no app for a URL without one.
    static func resolved(_ url: URL, fileExists: @escaping (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> URL {
        guard url.scheme == nil, url.host == nil, url.path.hasPrefix("/"),
              let target = target(url, disk: Disk(exists: fileExists)) else { return url }
        return URL(fileURLWithPath: target.path)
    }

    /// Opens a file link and hands every other link to `openLink`. `openInWorkspace` takes a file first and says
    /// whether it showed it; the rest opens through `NSWorkspace`.
    /// SwiftUI's `openURL` turns `file:` URLs down without opening anything, even for a file that exists.
    @MainActor
    static func open(_ url: URL, directory: String? = nil, disk: Disk = Disk(),
                     openInWorkspace: (Target) -> Bool = { _ in false },
                     openFile: (URL) -> Bool = { NSWorkspace.shared.open($0) }, openLink: (URL) -> Void) {
        guard let target = target(url, directory: directory, disk: disk) else { return openLink(url) }
        if openInWorkspace(target) { return }
        if !openFile(URL(fileURLWithPath: target.path)) { NSSound.beep() }
    }

    /// `file`'s path inside the folder `directory`, or nil for a file outside it.
    static func workspacePath(of file: String, in directory: String) -> String? {
        let root = URL(fileURLWithPath: directory).standardizedFileURL.path
        let path = URL(fileURLWithPath: file).standardizedFileURL.path
        guard path.hasPrefix(root + "/") else { return nil }
        return String(path.dropFirst(root.count + 1))
    }

    // MARK: Paths written without a link

    private static let extensionlessNames: Set<String> = [
        "Makefile", "makefile", "GNUmakefile", "Dockerfile", "Containerfile", "Justfile", "justfile", "Rakefile", "Gemfile",
        "Procfile", "Brewfile", "Caddyfile", "Vagrantfile", "Jenkinsfile", "Podfile", "Fastfile", "BUILD", "WORKSPACE",
        "LICENSE", "LICENCE", "COPYING", "NOTICE", "AUTHORS", "CONTRIBUTORS", "CHANGELOG", "README", "CODEOWNERS",
    ]
    private static let elidedSegment = #/(?:^|/)(?:\.{3,}|…)(?:/|$)/#
    private static let fileExtension = #/\.[A-Za-z0-9_-]+$/#
    private static let versionSuffix = #/[0-9]\.[0-9][^.]*$/#
    private static let prosePath: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"(?:^|(?<=[\s(\["'「（]))(?:~/|/)[^\s<>"'`]+"#, options: .anchorsMatchLines)
    }()
    private static let maxCandidates = 64

    /// An inline code span that reads as a file path, split into the path and the line after it (T3 Code's
    /// inlineCodeFilePathCandidate): no spaces, a slash or a position, and for a path with no `/`, `./` or `~/` in
    /// front, a file-shaped last name.
    static func inlineCodeCandidate(_ code: String) -> (path: String, line: Int?)? {
        let text = code.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.utf16.count <= 1024,
              !text.contains(where: { $0.isWhitespace || $0 == "`" || $0 == "<" || $0 == ">" }),
              !text.contains("://") else { return nil }
        let position = text.firstMatch(of: inlinePosition)
        let path = position.map { String(text[..<$0.range.lowerBound]) } ?? text
        let line = position.flatMap { $0.1 ?? $0.2 }.flatMap { Int($0) }
        guard !path.isEmpty, position != nil || path.contains("/"), path.firstMatch(of: elidedSegment) == nil,
              position?.0.hasPrefix("#") != true || !path.contains("#") else { return nil }
        if path.hasPrefix("/") || path.hasPrefix("./") || path.hasPrefix("../") || path.hasPrefix("~/") {
            return (path, line)
        }
        guard !path.hasSuffix("/"), let name = path.split(separator: "/").last.map(String.init) else { return nil }
        if extensionlessNames.contains(name) { return (path, line) }
        guard name.firstMatch(of: fileExtension) != nil, name.firstMatch(of: versionSuffix) == nil else { return nil }
        return (path, line)
    }

    /// The link for a file at `path`: its `file:` URL, with the line as a `#L42` fragment.
    static func url(for target: Target) -> URL {
        let file = URL(fileURLWithPath: target.path)
        guard let line = target.line, var parts = URLComponents(url: file, resolvingAgainstBaseURL: false) else { return file }
        parts.fragment = "L\(line)"
        return parts.url ?? file
    }

    /// Gives file paths the reply wrote as inline code, and absolute paths in its prose, the link a Markdown link
    /// to them has, without changing selection offsets. Only a regular file that exists gets one, so a branch name
    /// or a MIME type stays as it is.
    static func addMissingLinks(to text: NSMutableAttributedString, directory: String?, disk: Disk = Disk()) {
        let string = text.string as NSString
        let full = NSRange(location: 0, length: string.length)
        guard string.range(of: "/").location != NSNotFound || string.range(of: ":").location != NSNotFound ||
                string.range(of: "#").location != NSNotFound else { return }
        var remaining = maxCandidates
        func link(_ path: String, line: Int?, range: NSRange) {
            guard remaining > 0, let file = absolutePath(path, directory: directory, disk: disk) else { return }
            remaining -= 1
            if disk.isFile(file) { text.addAttribute(.link, value: url(for: Target(path: file, line: line)), range: range) }
        }
        var code: [NSRange] = []
        text.enumerateAttributes(in: full) { attributes, range, _ in
            let intent = InlinePresentationIntent(rawValue: (attributes[.inlinePresentationIntent] as? NSNumber)?.uintValue ?? 0)
            if intent.contains(.code), attributes[.link] == nil { code.append(range) }
        }
        for range in code {
            guard let candidate = inlineCodeCandidate(string.substring(with: range)) else { continue }
            link(candidate.path, line: candidate.line, range: range)
        }
        guard string.range(of: "/").location != NSNotFound else { return }
        for match in prosePath.matches(in: text.string, range: full) {
            var range = match.range
            let punctuation = CharacterSet(charactersIn: ".,;:!?)]}、。）」")
            while range.length > 1, let scalar = UnicodeScalar(string.character(at: NSMaxRange(range) - 1)),
                  punctuation.contains(scalar) {
                range.length -= 1
            }
            var blocked = false
            text.enumerateAttributes(in: range) { attributes, _, stop in
                let intent = InlinePresentationIntent(rawValue: (attributes[.inlinePresentationIntent] as? NSNumber)?.uintValue ?? 0)
                if attributes[.link] != nil || intent.contains(.code) {
                    blocked = true
                    stop.pointee = true
                }
            }
            guard !blocked else { continue }
            let written = string.substring(with: range)
            let position = written.firstMatch(of: inlinePosition)
            let path = position.map { String(written[..<$0.range.lowerBound]) } ?? written
            link(path, line: position.flatMap { $0.1 ?? $0.2 }.flatMap { Int($0) }, range: range)
        }
    }
}

private struct OpenWorkspaceFileKey: EnvironmentKey {
    static let defaultValue: (@MainActor (ChatFileLink.Target) -> Bool)? = nil
}

extension EnvironmentValues {
    /// Shows a file of the open thread's workspace in its Files panel, and says whether it did.
    var openWorkspaceFile: (@MainActor (ChatFileLink.Target) -> Bool)? {
        get { self[OpenWorkspaceFileKey.self] }
        set { self[OpenWorkspaceFileKey.self] = newValue }
    }
}

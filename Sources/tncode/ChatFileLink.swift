import AppKit

/// A chat link to a file on this Mac, as in `[Foo.swift](/Users/…/Foo.swift:42)` or `[Foo.swift](file:///Users/…/Foo.swift)`.
/// It opens in the file's default app, and an app bundle launches.
enum ChatFileLink {
    /// The `file:` URL for a link to an absolute path; any other link as it is.
    /// Markdown leaves such a link without a scheme, and macOS has no app for a URL without one.
    /// A `:line` or `:line:column` suffix is dropped when the path with it does not exist but the path without it does.
    static func resolved(_ url: URL, fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> URL {
        guard url.scheme == nil, url.host == nil, url.path.hasPrefix("/") else { return url }
        var path = url.path
        if !fileExists(path), let suffix = path.firstMatch(of: #/:[0-9]+(?::[0-9]+)?$/#) {
            let file = String(path[..<suffix.range.lowerBound])
            if fileExists(file) { path = file }
        }
        return URL(fileURLWithPath: path)
    }

    /// Opens a file link through `NSWorkspace` and hands every other link to `openLink`.
    /// SwiftUI's `openURL` turns `file:` URLs down without opening anything, even for a file that exists.
    @MainActor
    static func open(_ url: URL, openFile: (URL) -> Bool = { NSWorkspace.shared.open($0) }, openLink: (URL) -> Void) {
        let target = resolved(url)
        guard target.isFileURL else { return openLink(url) }
        if !openFile(target) { NSSound.beep() }
    }
}

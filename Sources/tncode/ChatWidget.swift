import Foundation
import SwiftUI

extension ChatWidget {
    /// The folder of a thread's history that keeps its widgets (visualize-tools.mjs's widgetFolder).
    static let folder = "visualizations"
    /// show_widget takes 400,000 characters, which UTF-8 keeps within this.
    static let maxBytes = 1_600_000

    /// The widget's HTML, from the thread's history folder `history`.
    func html(in history: URL) throws -> String {
        let file = history.appendingPathComponent(Self.folder, isDirectory: true)
            .appendingPathComponent("\(id.uuidString).html", isDirectory: false)
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= Self.maxBytes else {
            throw CocoaError(.fileReadUnknown)
        }
        guard let html = String(data: try Data(contentsOf: file), encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return html
    }
}

/// The app's colors and fonts as the CSS variables visualize-tools.mjs's read_me lists, so a widget follows the
/// theme the way Claude Desktop's widgets follow its own.
struct ChatWidgetTheme: Equatable {
    /// `light` or `dark`, for the frame's `color-scheme`.
    let colorScheme: String
    /// A `:root` rule that sets the variables.
    let variables: String

    init(palette: T3Palette, typography: T3Typography) {
        let dark = palette.isDark
        colorScheme = dark ? "dark" : "light"
        let colors: [(String, Color)] = [
            ("text", palette.foreground),
            ("text-secondary", palette.mutedForeground),
            ("background", palette.canvas),
            ("surface", palette.card),
            ("surface-muted", palette.muted),
            ("border", palette.border),
            ("accent", palette.primary),
            ("on-accent", palette.primaryForeground),
            ("link", palette.link),
            ("success", palette.success),
            ("warning", palette.warning),
            ("danger", palette.destructive),
            ("info", palette.info),
            ("code-background", palette.codeBackground),
        ]
        let declarations = colors.map { "--color-\($0.0): \(Self.css($0.1, dark: dark));" } + [
            "--font-sans: \(Self.family(typography.sans, fallback: "-apple-system, system-ui, sans-serif"));",
            "--font-mono: \(Self.family(typography.code, fallback: "ui-monospace, \"SF Mono\", Menlo, monospace"));",
            "--radius: 10px;",
        ]
        variables = ":root { " + declarations.joined(separator: " ") + " }"
    }

    /// The style of the frame that holds the widget: the variables, the text color and font, and no background, so
    /// the conversation shows behind it.
    var frameStyle: String {
        """
        \(variables)
            :root { color-scheme: \(colorScheme); color: var(--color-text); background: transparent; }
            body { display: flow-root; margin: 0; font: 14px var(--font-sans); }
        """
    }

    /// `color` as CSS, in sRGB.
    static func css(_ color: Color, dark: Bool) -> String {
        var environment = EnvironmentValues()
        environment.colorScheme = dark ? .dark : .light
        let resolved = color.resolve(in: environment)
        func channel(_ value: Float) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        let rgb = "\(channel(resolved.red)) \(channel(resolved.green)) \(channel(resolved.blue))"
        let alpha = min(max(resolved.opacity, 0), 1)
        return alpha >= 0.999 ? "rgb(\(rgb))" : "rgb(\(rgb) / \(String(format: "%.3f", alpha)))"
    }

    /// A font family the user chose, ahead of the system's; an empty choice is the system's.
    static func family(_ name: String, fallback: String) -> String {
        let cleaned = String(name.filter { !"\"'\\<>;{}".contains($0) && !$0.isNewline })
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? fallback : "\"\(cleaned)\", \(fallback)"
    }
}

private struct ChatWidgetDirectoryKey: EnvironmentKey {
    static let defaultValue: URL? = nil
}

extension EnvironmentValues {
    /// The history folder of the thread a transcript shows, which keeps the widgets its agent showed.
    var chatWidgetDirectory: URL? {
        get { self[ChatWidgetDirectoryKey.self] }
        set { self[ChatWidgetDirectoryKey.self] = newValue }
    }
}

/// A widget from show_widget in a transcript row: its HTML from the thread's history folder, drawn in the offline
/// frame of an HTML preview with the app's theme.
struct ChatWidgetPreview: View {
    let widget: ChatWidget
    @Environment(\.chatWidgetDirectory) private var directory
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.t3Themes) private var t3Themes
    @Environment(\.t3Typography) private var typography

    var body: some View {
        Content(widget: widget, directory: directory,
                theme: ChatWidgetTheme(palette: T3Palette(colorScheme, t3Themes), typography: typography))
            .id([directory?.path ?? "", widget.id.uuidString])
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: widget.title))
            .accessibilityIdentifier("chat-widget-\(widget.id.uuidString)")
    }

    private struct Content: View {
        let widget: ChatWidget
        let directory: URL?
        let theme: ChatWidgetTheme
        enum LoadState { case loading, ready(String), unavailable }
        @State private var state = LoadState.loading

        var body: some View {
            Group {
                switch state {
                case .ready(let html): ChatVisualizationWebView(html: html, theme: theme)
                case .unavailable:
                    Text("Unable to load this HTML preview.")
                        .t3Font(size: 12)
                        .foregroundStyle(.secondary)
                case .loading:
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .frame(height: ChatVisualizationWebView.initialHeight)
                }
            }
            .task {
                guard let directory else {
                    state = .unavailable
                    return
                }
                do {
                    let html = try await loadWorkspaceFiles { [widget] in try widget.html(in: directory) }
                    try Task.checkCancellation()
                    state = .ready(html)
                } catch {
                    if !Task.isCancelled { state = .unavailable }
                }
            }
        }
    }
}

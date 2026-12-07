import SwiftUI

struct PullRequestMarkdownCode: View {
    let language: String?
    let code: String
    let palette: T3Palette

    @Environment(\.t3Typography) private var typography
    @State private var wraps = true

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestMarkdownCode.body")
        let codeText = PullRequestSyntaxText(code: code, language: language, palette: palette)
            .lineSpacing(CGFloat(typography.codeSize) * 0.18)
            .padding(.horizontal, 15)
            .padding(.top, 5)
            .padding(.bottom, 13)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 2) {
                if language?.lowercased() == "swift" {
                    Image(systemName: "swift")
                        .t3Font(size: 13)
                        .foregroundStyle(palette.warning)
                        .accessibilityLabel(Text(verbatim: "Swift"))
                } else if let language {
                    Text(verbatim: language)
                        .t3Font(size: 11, design: .monospaced)
                        .foregroundStyle(palette.mutedForeground)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                let label = wraps ? "Disable line wrap" : "Wrap lines"
                Button { wraps.toggle() } label: {
                    Image(systemName: "arrow.turn.down.left")
                }
                .buttonStyle(T3IconButtonStyle(size: 24, foreground: wraps ? palette.foreground : nil))
                .help(Text(localized: label))
                .accessibilityLabel(Text(localized: label))
                .accessibilityAddTraits(wraps ? .isSelected : [])
                PullRequestMarkdownCopyButton(label: "Copy code", palette: palette) { code }
            }
            .padding(.leading, 12)
            .padding(.trailing, 6)
            .padding(.top, 6)
            if wraps {
                codeText
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView(.horizontal) {
                    codeText.fixedSize(horizontal: true, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.codeBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.codeBorder) }
    }

}

struct PullRequestSyntaxText: View {
    let code: String
    let language: String?
    let palette: T3Palette
    @State private var highlight = HighlightCache()

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestSyntaxText.body")
        Text(highlight.value(for: code, language: language, palette: palette))
            .t3CodeFont()
            .foregroundStyle(palette.foreground)
    }

    private final class HighlightCache {
        struct Input: Equatable {
            let code: String
            let language: String?
            let colors: PullRequestMarkdownSyntax.Colors
        }

        private var input: Input?
        private var text = AttributedString()

        func value(for code: String, language: String?, palette: T3Palette) -> AttributedString {
            let input = Input(code: code, language: language, colors: .init(palette))
            if self.input != input {
                self.input = input
                text = PullRequestMarkdownSyntax.highlight(code, language: language, colors: input.colors)
            }
            return text
        }
    }
}

enum PullRequestMarkdownSyntax {
    struct Colors: Equatable {
        let keyword: Color
        let declaration: Color
        let literal: Color
        let comment: Color

        init(_ palette: T3Palette) {
            if palette.isDefaultTheme {
                keyword = Color(hex: palette.isDark ? 0xFF7AB2 : 0xAE1952)
                declaration = Color(hex: palette.isDark ? 0xFFD18E : 0x8E480E)
                literal = Color(hex: palette.isDark ? 0x8DDCF6 : 0x075B75)
            } else {
                keyword = palette.info
                declaration = palette.warning
                literal = palette.success
            }
            comment = palette.mutedForeground
        }
    }

    private static let slashComments = #"\/\/[^\r\n]*|\/\*(?:[^*]|\*(?!\/))*(?:\*\/|\z)"#
    private static let hashComment = #"#[^\r\n]*"#
    private static let tokens = #"(?<string>"(?:[^"\\\r\n]|\\[^\r\n])*"|'(?:[^'\\\r\n]|\\[^\r\n])*'|`[^`\r\n]*`)|\b(?<number>(?:0[xX][\da-fA-F_]+|\d[\d_]*(?:\.\d[\d_]*)?))\b|(?<operator>[=+\-!<>%*&|^~]+)|(?<assignment>\b[A-Za-z_][A-Za-z_0-9]*\b(?=[ \t]*=(?![=>])))|(?<word>\b[A-Za-z_][A-Za-z_0-9]*\b)"#
    private static let slashLanguages: Set<String> = [
        "swift", "c", "cpp", "c++", "h", "objc", "cs", "csharp", "go", "java", "js", "javascript",
        "jsx", "json", "jsonc", "kotlin", "kt", "php", "rust", "rs", "ts", "typescript", "tsx",
    ]
    private static let hashLanguages: Set<String> = [
        "bash", "fish", "py", "python", "rb", "ruby", "sh", "shell", "toml", "yaml", "yml", "zsh",
    ]
    private static let declarations: Set<String> = [
        "class", "const", "def", "enum", "func", "function", "let", "struct", "typealias", "var",
    ]
    private static let keywords = declarations.union([
        "async", "await", "break", "case", "catch", "continue", "default", "defer", "do", "else", "export",
        "extends", "extern", "false", "finally", "fn", "for", "from", "guard", "if", "impl", "import",
        "in", "interface", "nil", "null", "None", "package", "private", "protocol", "pub", "public",
        "return", "static", "switch", "throw", "throws", "trait", "true", "try", "undefined", "use", "while",
    ])

    private static let slashTokenizer = tokenizer(comment: slashComments)
    private static let hashTokenizer = tokenizer(comment: hashComment)

    private static func tokenizer(comment: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: "(?<comment>" + comment + ")|" + tokens)
    }

    static func highlight(_ code: String, language: String?, colors: Colors) -> AttributedString {
        guard code.utf8.count <= 24 * 1024, let language = language?.lowercased() else {
            return AttributedString(code)
        }
        let tokenizer = slashLanguages.contains(language) ? slashTokenizer
            : hashLanguages.contains(language) ? hashTokenizer : nil
        guard let tokenizer else { return AttributedString(code) }
        var fragments: [AttributedString] = []
        var start = code.startIndex
        var followsDeclaration = false
        tokenizer.enumerateMatches(in: code, range: NSRange(code.startIndex..., in: code)) { match, _, _ in
            guard let match, let range = Range(match.range, in: code) else { return }
            let color: Color
            if match.range(withName: "comment").location != NSNotFound {
                color = colors.comment
            } else if match.range(withName: "assignment").location != NSNotFound {
                color = colors.declaration
                followsDeclaration = false
            } else if match.range(withName: "word").location != NSNotFound {
                let word = String(code[range])
                if keywords.contains(word) {
                    followsDeclaration = declarations.contains(word)
                    color = colors.keyword
                } else if followsDeclaration {
                    followsDeclaration = false
                    color = colors.declaration
                } else {
                    return
                }
            } else {
                followsDeclaration = false
                color = colors.literal
            }
            if start < range.lowerBound {
                fragments.append(AttributedString(String(code[start..<range.lowerBound])))
            }
            var token = AttributedString(String(code[range]))
            token.foregroundColor = color
            fragments.append(token)
            start = range.upperBound
        }
        fragments.append(AttributedString(String(code[start...])))
        return PullRequestMarkdownBlock.joined(fragments[...])
    }
}

struct PullRequestMarkdownCopyButton: View {
    let label: LocalizedStringKey
    let palette: T3Palette
    let contents: () -> String

    @State private var copied = false

    var body: some View {
        let _ = DiagnosticActivity.shared.count("PullRequestMarkdownCopyButton.body")
        let title: LocalizedStringKey = copied ? "Copied" : label
        Button {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            copied = pasteboard.setString(contents(), forType: .string)
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(T3IconButtonStyle(size: 24, foreground: copied ? palette.primary : nil))
        .help(Text(title))
        .accessibilityLabel(Text(title))
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
            copied = false
        }
    }
}

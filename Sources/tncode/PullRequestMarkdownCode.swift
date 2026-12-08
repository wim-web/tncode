import SwiftUI

struct PullRequestMarkdownCode: View {
    let language: String?
    let code: String
    let palette: T3Palette

    @Environment(\.t3Typography) private var typography
    @State private var wraps = true

    var body: some View {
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
    @State private var highlight = PullRequestMarkdownSyntax.Cache()

    var body: some View {
        Text(highlight.value(for: code, language: language, palette: palette))
            .t3CodeFont()
            .foregroundStyle(palette.foreground)
    }
}

enum PullRequestMarkdownSyntax {
    /// The last highlighted text of one view, so a view that updates with the same code does not tokenize it again.
    final class Cache {
        private struct Input: Equatable {
            let code: String
            let language: String?
            let colors: Colors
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

    struct Colors: Equatable {
        let keyword: Color
        let declaration: Color
        let literal: Color
        let comment: Color
        /// A diff's added and removed lines.
        let added: Color
        let removed: Color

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
            added = palette.success
            removed = palette.destructiveForeground
        }
    }

    private static let slashComments = #"\/\/[^\r\n]*|\/\*(?:[^*]|\*(?!\/))*(?:\*\/|\z)"#
    private static let hashComment = #"#[^\r\n]*"#
    private static let tokens = #"(?<string>"(?:[^"\\\r\n]|\\[^\r\n])*"|'(?:[^'\\\r\n]|\\[^\r\n])*'|`[^`\r\n]*`)|\b(?<number>(?:0[xX][\da-fA-F_]+|\d[\d_]*(?:\.\d[\d_]*)?))\b|(?<operator>[=+\-!<>%*&|^~]+)|(?<assignment>\b[A-Za-z_][A-Za-z_0-9]*\b(?=[ \t]*=(?![=>])))|(?<word>\b[A-Za-z_][A-Za-z_0-9]*\b)"#
    private static let dashComment = #"--[^\r\n]*"#
    private static let slashLanguages: Set<String> = [
        "swift", "c", "cpp", "c++", "cc", "cxx", "h", "hpp", "objc", "objective-c", "m", "mm", "cs", "csharp", "go",
        "golang", "java", "js", "javascript", "mjs", "cjs", "jsx", "json", "jsonc", "json5", "kotlin", "kt", "kts", "php",
        "rust", "rs", "ts", "typescript", "mts", "cts", "tsx", "dart", "scala", "groovy", "gradle", "zig", "proto",
        "protobuf", "css", "scss", "less", "glsl", "metal",
    ]
    private static let hashLanguages: Set<String> = [
        "bash", "fish", "py", "python", "rb", "ruby", "sh", "shell", "shellscript", "console", "toml", "yaml", "yml", "zsh",
        "perl", "pl", "r", "dockerfile", "docker", "makefile", "make", "ini", "conf", "properties", "env", "dotenv", "nix",
        "elixir", "ex", "exs", "powershell", "pwsh", "ps1", "tcl", "graphql", "gql", "hcl", "terraform", "tf", "cmake", "jq",
        "gitignore",
    ]
    private static let dashLanguages: Set<String> = ["sql", "postgres", "postgresql", "mysql", "sqlite", "plsql", "lua", "haskell", "hs", "elm", "ada"]
    private static let diffLanguages: Set<String> = ["diff", "patch", "udiff"]
    private static let declarations: Set<String> = [
        "class", "const", "def", "enum", "func", "function", "let", "struct", "typealias", "var",
    ]
    private static let keywords = declarations.union([
        "async", "await", "break", "case", "catch", "continue", "default", "defer", "do", "else", "export",
        "extends", "extern", "false", "finally", "fn", "for", "from", "guard", "if", "impl", "import",
        "in", "interface", "nil", "null", "None", "package", "private", "protocol", "pub", "public",
        "return", "static", "switch", "throw", "throws", "trait", "true", "try", "undefined", "use", "while",
        "actor", "as", "assert", "elif", "except", "extension", "fileprivate", "final", "inout", "internal", "is",
        "lambda", "match", "mut", "mutating", "namespace", "new", "nullptr", "override", "pass", "raise", "self", "super",
        "then", "this", "typeof", "instanceof", "unsafe", "void", "with", "yield", "True", "False", "fi", "done", "esac",
        "local", "end", "elsif", "unless", "until", "not", "and", "or",
    ])
    /// SQL's words, which it writes in either case.
    private static let sqlKeywords: Set<String> = [
        "select", "from", "where", "insert", "into", "values", "update", "set", "delete", "create", "alter", "drop",
        "table", "index", "view", "join", "left", "right", "inner", "outer", "full", "cross", "on", "group", "by", "order",
        "having", "limit", "offset", "union", "all", "distinct", "as", "and", "or", "not", "null", "is", "in", "like",
        "between", "exists", "case", "when", "then", "else", "end", "primary", "key", "foreign", "references", "default",
        "constraint", "unique", "begin", "commit", "rollback", "transaction", "with", "returning", "asc", "desc", "true",
        "false", "if", "add", "column", "database", "schema", "grant", "explain", "analyze",
    ]

    private static let slashTokenizer = tokenizer(comment: slashComments)
    private static let hashTokenizer = tokenizer(comment: hashComment)
    private static let dashTokenizer = tokenizer(comment: dashComment)

    /// A fence's language: the first word of its info string, as in `swift title="Foo.swift"` or `ts {1,3}`.
    static func languageName(_ info: String?) -> String? {
        info?.split(whereSeparator: { $0.isWhitespace || $0 == "{" || $0 == "," || $0 == ":" }).first.map { $0.lowercased() }
    }

    /// A unified diff: added lines, removed lines, and hunk and file headers.
    private static func highlightDiff(_ code: String, colors: Colors) -> AttributedString {
        var fragments: [AttributedString] = []
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            var text = AttributedString(String(line) + (index < lines.count - 1 ? "\n" : ""))
            if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") {
                text.foregroundColor = colors.comment
            } else if line.hasPrefix("@@") {
                text.foregroundColor = colors.literal
            } else if line.hasPrefix("+") {
                text.foregroundColor = colors.added
            } else if line.hasPrefix("-") {
                text.foregroundColor = colors.removed
            }
            fragments.append(text)
        }
        return PullRequestMarkdownBlock.joined(fragments[...])
    }

    private static func tokenizer(comment: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: "(?<comment>" + comment + ")|" + tokens)
    }

    static func highlight(_ code: String, language: String?, colors: Colors) -> AttributedString {
        guard code.utf8.count <= 24 * 1024, let language = languageName(language) else {
            return AttributedString(code)
        }
        if diffLanguages.contains(language) { return highlightDiff(code, colors: colors) }
        let sql = dashLanguages.contains(language) && !["lua", "haskell", "hs", "elm", "ada"].contains(language)
        let tokenizer = slashLanguages.contains(language) ? slashTokenizer
            : hashLanguages.contains(language) ? hashTokenizer
            : dashLanguages.contains(language) ? dashTokenizer : nil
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
                if sql ? sqlKeywords.contains(word.lowercased()) : keywords.contains(word) {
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

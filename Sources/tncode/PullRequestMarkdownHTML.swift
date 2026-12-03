import Foundation

enum PullRequestMarkdownHTML {
    struct Element {
        enum Media {
            case image(alt: String, sources: [String])
            case video(label: String?, sources: [String])
        }

        let media: Media
        var link: String? = nil
    }

    private struct Tag {
        let name: String
        let closing: Bool
        let attributes: [String: String]

        subscript(_ key: String) -> String? { attributes[key] }
    }

    static func startsContainer(_ html: String) -> Bool {
        var text = html[...]
        guard let tag = popTag(&text), !tag.closing else { return false }
        return ["video", "picture", "a"].contains(tag.name)
    }

    static func singleElement(_ html: String, dark: Bool) -> Element? {
        var text = html[...]
        guard let element = element(in: &text, dark: dark), text.allSatisfy(\.isWhitespace) else { return nil }
        return element
    }

    static func element(in text: inout Substring, dark: Bool) -> Element? {
        var rest = text
        guard let tag = popTag(&rest), !tag.closing else { return nil }
        let result: Element
        switch tag.name {
        case "img":
            result = Element(media: .image(alt: tag["alt"] ?? "", sources: [tag["src"]].compactMap { $0 }))
        case "video":
            guard let children = children(of: "video", in: &rest, allowing: ["source"]) else { return nil }
            let sources = [tag["src"]].compactMap { $0 } + children.compactMap { $0["src"] }
            result = Element(media: .video(label: tag["aria-label"] ?? tag["title"], sources: sources))
        case "picture":
            guard let children = children(of: "picture", in: &rest, allowing: ["source", "img"]),
                  let image = children.first(where: { $0.name == "img" }) else { return nil }
            let scheme = dark ? "dark" : "light"
            let variant = children.first { child in
                guard child.name == "source", let media = child["media"]?.lowercased(),
                      let match = media.wholeMatch(of: #/\(\s*prefers-color-scheme\s*:\s*(dark|light)\s*\)/#)
                else { return false }
                return match.1 == scheme && child["srcset"] != nil
            }
            let firstCandidate = variant?["srcset"]?.split(whereSeparator: { $0.isWhitespace || $0 == "," }).first
            let sources = [firstCandidate.map(String.init), image["src"]].compactMap { $0 }
            result = Element(media: .image(alt: image["alt"] ?? "", sources: sources))
        case "a":
            rest = rest.drop(while: \.isWhitespace)
            guard !startsAnchor(rest), var enclosed = element(in: &rest, dark: dark) else { return nil }
            rest = rest.drop(while: \.isWhitespace)
            guard let close = popTag(&rest), close.closing, close.name == "a" else { return nil }
            enclosed.link = tag["href"]
            result = enclosed
        default:
            return nil
        }
        text = rest
        return result
    }

    private static func startsAnchor(_ text: Substring) -> Bool {
        var rest = text
        return popTag(&rest)?.name == "a"
    }

    private static func children(of name: String, in text: inout Substring, allowing names: Set<String>) -> [Tag]? {
        var result: [Tag] = []
        for _ in 0..<16 {
            text = text.drop(while: { $0 != "<" })
            guard let tag = popTag(&text) else { return nil }
            if tag.closing, tag.name == name { return result }
            guard !tag.closing, names.contains(tag.name) else { return nil }
            result.append(tag)
        }
        return nil
    }

    private static func popTag(_ text: inout Substring) -> Tag? {
        guard let match = text.prefixMatch(of: #/<(\/?)([a-zA-Z][a-zA-Z0-9-]*)((?:[^<>"']|"[^"]*"|'[^']*')*)>/#),
              match.3.isEmpty || match.3.first?.isWhitespace == true || match.3 == "/" else { return nil }
        var attributes: [String: String] = [:]
        var rest = match.3.drop(while: \.isWhitespace)
        let attribute = #/([a-zA-Z_:][a-zA-Z0-9_:.-]*)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>\x60]+)))?/#
        while !rest.isEmpty, rest != "/" {
            guard let value = rest.prefixMatch(of: attribute) else { return nil }
            let key = value.1.lowercased()
            if attributes[key] == nil {
                attributes[key] = decodeEntities(value.2 ?? value.3 ?? value.4 ?? "")
            }
            rest = rest[value.range.upperBound...].drop(while: \.isWhitespace)
        }
        text = text[match.range.upperBound...]
        return Tag(name: match.2.lowercased(), closing: !match.1.isEmpty, attributes: attributes)
    }

    static func signedUploadURL(in html: String) -> URL? {
        for match in html.matches(of: #/(?i:<img)(?=[\s\/>])/#) {
            var text = html[match.range.lowerBound...]
            guard let source = popTag(&text)?["src"], let url = URL(string: source),
                  url.scheme == "https", url.host?.lowercased() == "private-user-images.githubusercontent.com",
                  url.port == nil, url.user == nil, url.password == nil, url.fragment == nil,
                  URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: {
                      $0.name == "jwt" && $0.value?.isEmpty == false
                  }) == true else { continue }
            return url
        }
        return nil
    }

    private static func decodeEntities(_ text: Substring) -> String {
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}"]
        return String(text).replacing(#/&(#(?:[xX][0-9a-fA-F]{1,8}|[0-9]{1,8})|[a-zA-Z]{2,8});/#) { match in
            if let value = named[String(match.1)] { return value }
            if match.1.first == "#" {
                var digits = match.1.dropFirst()
                let isHex = digits.first?.lowercased() == "x"
                if isHex { digits = digits.dropFirst() }
                if let number = UInt32(digits, radix: isHex ? 16 : 10), let scalar = Unicode.Scalar(number) {
                    return String(scalar)
                }
            }
            return String(match.0)
        }
    }
}

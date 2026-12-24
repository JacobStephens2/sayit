import Foundation

/// Extracts speech text without rendering a document or resolving resources.
struct HTMLTextExtractor {
    private static let hidden: Set<String> = [
        "script", "style", "head", "noscript", "template", "svg", "canvas", "iframe", "object"
    ]
    private static let blocks: Set<String> = [
        "p", "div", "main", "section", "article", "header", "footer", "nav", "aside",
        "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "address", "figure",
        "figcaption", "details", "summary", "fieldset", "legend", "dl", "dt", "dd",
        "ul", "ol", "table", "caption", "form", "hr"
    ]

    let options: TextCleaningOptions

    func extract(_ source: String) -> (text: String, removedCodeBlocks: Int) {
        guard options.stripHTML || options.stripCodeBlocks else { return (source, 0) }
        var remaining = source[...]
        var output = ""
        var skipped: String?
        var removed = 0

        while !remaining.isEmpty {
            let text = remaining.prefix { $0 != "<" }
            if skipped == nil {
                output += options.stripHTML ? Self.decodeEntities(text) : String(text)
            }
            remaining = remaining[text.endIndex...]
            guard !remaining.isEmpty else { break }

            let start = remaining
            guard let tag = Self.readTag(from: &remaining) else {
                if skipped == nil { output += start[..<remaining.startIndex] }
                continue
            }
            if let open = skipped {
                if tag.closing && tag.name == open { skipped = nil }
            } else if !tag.closing && options.stripHTML && Self.hidden.contains(tag.name) {
                skipped = tag.name
            } else if !tag.closing && tag.name == "pre" && options.stripCodeBlocks {
                skipped = tag.name
                removed += 1
                output += options.stripHTML ? "\n\n" : "<br><br>"
            } else if options.stripHTML {
                output += Self.separator(for: tag.name, closing: tag.closing)
            } else {
                output += start[..<remaining.startIndex]
            }
        }
        return (output, removed)
    }

    // Always consume at least the opening '<'. A malformed tag must never
    // make the next iteration rescan the same suffix.
    private static func readTag(from input: inout Substring) -> (name: String, closing: Bool)? {
        input.removeFirst()
        if input.hasPrefix("!--") {
            if let end = input.dropFirst(3).range(of: "-->", options: .literal) {
                input = input[end.upperBound...]
            } else {
                input = input[input.endIndex...]
            }
            return ("!", false)
        }
        let closing = input.first == "/"
        if closing { input.removeFirst() }
        guard let first = input.first, first.isLetter || first == "!" || first == "?" else {
            return nil
        }
        let name = input.prefix { !$0.isWhitespace && $0 != "/" && $0 != ">" && $0 != "<" }
        input = input[name.endIndex...]
        var quote: Character?
        while let character = input.first {
            if quote == nil && character == "<" { return nil }
            input.removeFirst()
            if let delimiter = quote {
                if character == delimiter { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return (name.lowercased(), closing)
            }
        }
        return nil
    }

    private static func separator(for name: String, closing: Bool) -> String {
        if blocks.contains(name) { return "\n\n" }
        switch name {
        case "br": return "\n"
        case "li", "tr": return closing ? "\n" : ""
        case "td", "th": return closing ? " " : ""
        default: return ""
        }
    }

    private static let entities = [
        "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "copy": "©", "reg": "®", "trade": "™", "hellip": "…", "ndash": "–", "mdash": "—",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "bull": "•"
    ]

    private static func decodeEntities(_ text: Substring) -> String {
        var remaining = text
        var result = ""
        while let ampersand = remaining.firstIndex(of: "&") {
            result += remaining[..<ampersand]
            remaining = remaining[ampersand...].dropFirst()
            // Bound lookahead even for text with no terminating semicolon.
            if let end = remaining.prefix(16).firstIndex(of: ";"),
               let value = entity(remaining[..<end]) {
                result += value
                remaining = remaining[end...].dropFirst()
            } else {
                result += "&"
            }
        }
        result += remaining
        return result
    }

    private static func entity(_ name: Substring) -> String? {
        guard name.first == "#" else { return entities[String(name)] }
        let hex = name.hasPrefix("#x") || name.hasPrefix("#X")
        let digits = name.dropFirst(hex ? 2 : 1)
        guard let number = UInt32(digits, radix: hex ? 16 : 10),
              let scalar = Unicode.Scalar(number) else { return nil }
        return String(scalar)
    }
}

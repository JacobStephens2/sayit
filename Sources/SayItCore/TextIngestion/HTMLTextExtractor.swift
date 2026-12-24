import Foundation

/// Extracts speech text without rendering a document or resolving resources.
struct HTMLTextExtractor {
    private static let hidden: Set<String> = [
        "script", "style", "head", "noscript", "template", "svg", "canvas", "iframe", "object"
    ]
    private static let rawText: Set<String> = ["script", "style", "title"]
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
        var skipped: [String] = []
        var removed = 0
        // A failed end-tag search covers every later offset, so repeated
        // empty tags do not rescan the same suffix.
        var noEndTagFrom: [String: String.Index] = [:]

        while !remaining.isEmpty {
            let text = remaining.prefix { $0 != "<" }
            if skipped.isEmpty {
                output += options.stripHTML ? Self.decodeEntities(text) : String(text)
            }
            remaining = remaining[text.endIndex...]
            guard !remaining.isEmpty else { break }

            // Inside raw text only an end tag can change the visible content.
            if let open = skipped.last, Self.rawText.contains(open), !remaining.hasPrefix("</") {
                remaining.removeFirst()
                continue
            }
            let start = remaining
            guard let tag = Self.readTag(from: &remaining) else {
                if skipped.isEmpty { output += start[..<remaining.startIndex] }
                continue
            }
            if skipped.last == "head", !tag.closing,
               tag.name == "body" || Self.blocks.contains(tag.name) {
                skipped.removeLast()
            }
            if let open = skipped.last, tag.closing && tag.name == open {
                skipped.removeLast()
            } else if !tag.closing && options.stripHTML && Self.hidden.contains(tag.name) {
                if !tag.selfClosing {
                    skipped.append(tag.name)
                } else if skipped.isEmpty {
                    // <script/>... </script> still hides the middle. No end tag leaves the rest.
                    let alreadyAbsent = noEndTagFrom[tag.name].map { $0 <= remaining.startIndex } ?? false
                    if !alreadyAbsent, let after = Self.index(afterEndTag: tag.name, in: remaining) {
                        remaining = remaining[after...]
                    } else if !alreadyAbsent {
                        noEndTagFrom[tag.name] = remaining.startIndex
                    }
                }
            } else if !skipped.isEmpty {
                continue
            } else if !tag.closing && tag.name == "pre" && options.stripCodeBlocks {
                skipped.append(tag.name)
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

    private struct Tag {
        let name: String
        let closing: Bool
        let selfClosing: Bool
    }

    // Always consume at least the opening '<'. A malformed tag must never
    // make the next iteration rescan the same suffix.
    private static func readTag(from input: inout Substring) -> Tag? {
        input.removeFirst()
        if input.hasPrefix("!--") {
            input.removeFirst(3)
            // Search on native indices. Bridging every remaining suffix to
            // Foundation copies non-ASCII text repeatedly.
            while !input.isEmpty && !input.hasPrefix("-->") { input.removeFirst() }
            input = input.dropFirst(3)
            return Tag(name: "!", closing: false, selfClosing: true)
        }
        let closing = input.first == "/"
        if closing { input.removeFirst() }
        guard let first = input.first, first.isLetter || first == "!" || first == "?" else {
            return nil
        }
        // A trailing NUL is not part of the name, so <script\0> is still script.
        var name = input.prefix { !$0.isWhitespace && $0 != "/" && $0 != ">" && $0 != "<" }
        input = input[name.endIndex...]
        if !closing {
            while name.last == "\0" { name = name.dropLast() }
        }
        var quote: Character?
        var previous: Character?
        while let character = input.first {
            if quote == nil && character == "<" { return nil }
            input.removeFirst()
            if let delimiter = quote {
                if character == delimiter { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return Tag(name: name.lowercased(), closing: closing, selfClosing: previous == "/")
            }
            previous = character
        }
        return nil
    }

    /// Index just after a case-insensitive `</name>` end tag, or nil if it is absent.
    private static func index(afterEndTag name: String, in input: Substring) -> String.Index? {
        let target = name.lowercased()
        var cursor = input.startIndex
        while let bracket = input[cursor...].firstIndex(of: "<") {
            let afterBracket = input.index(after: bracket)
            guard afterBracket < input.endIndex, input[afterBracket] == "/" else {
                cursor = afterBracket
                continue
            }
            var scan = input.index(after: afterBracket)
            let candidateStart = scan
            while scan < input.endIndex {
                let character = input[scan]
                if character.isWhitespace || character == "/" || character == ">" || character == "<" {
                    break
                }
                scan = input.index(after: scan)
            }
            if input[candidateStart..<scan].lowercased() == target,
               scan < input.endIndex,
               input[scan] != "<" {
                while scan < input.endIndex, input[scan] != ">", input[scan] != "<" {
                    scan = input.index(after: scan)
                }
                if scan < input.endIndex, input[scan] == ">" {
                    return input.index(after: scan)
                }
            }
            cursor = afterBracket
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
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "bull": "•",
        "cent": "¢", "pound": "£", "yen": "¥", "euro": "€", "sect": "§", "para": "¶",
        "laquo": "«", "raquo": "»", "deg": "°", "plusmn": "±", "times": "×", "divide": "÷",
        "frac14": "¼", "frac12": "½", "frac34": "¾", "micro": "µ", "szlig": "ß",
        "Agrave": "À", "Aacute": "Á", "Acirc": "Â", "Atilde": "Ã", "Auml": "Ä", "Aring": "Å",
        "AElig": "Æ", "Ccedil": "Ç", "Egrave": "È", "Eacute": "É", "Ecirc": "Ê", "Euml": "Ë",
        "Igrave": "Ì", "Iacute": "Í", "Icirc": "Î", "Iuml": "Ï", "ETH": "Ð", "Ntilde": "Ñ",
        "Ograve": "Ò", "Oacute": "Ó", "Ocirc": "Ô", "Otilde": "Õ", "Ouml": "Ö", "Oslash": "Ø",
        "Ugrave": "Ù", "Uacute": "Ú", "Ucirc": "Û", "Uuml": "Ü", "Yacute": "Ý", "THORN": "Þ",
        "agrave": "à", "aacute": "á", "acirc": "â", "atilde": "ã", "auml": "ä", "aring": "å",
        "aelig": "æ", "ccedil": "ç", "egrave": "è", "eacute": "é", "ecirc": "ê", "euml": "ë",
        "igrave": "ì", "iacute": "í", "icirc": "î", "iuml": "ï", "eth": "ð", "ntilde": "ñ",
        "ograve": "ò", "oacute": "ó", "ocirc": "ô", "otilde": "õ", "ouml": "ö", "oslash": "ø",
        "ugrave": "ù", "uacute": "ú", "ucirc": "û", "uuml": "ü", "yacute": "ý", "thorn": "þ", "yuml": "ÿ"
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

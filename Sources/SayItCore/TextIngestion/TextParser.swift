import AppKit
import Foundation

struct TextParser: Sendable {
    /// Per representation, measured before decoding, format detection or cleanup.
    static let maximumInputBytes = 1_048_576
    var options = TextCleaningOptions()

    func parse(_ payload: TextSourcePayload) throws -> (
        text: String,
        sourceFormat: String,
        removedCodeBlocks: Int,
        normalizedWhitespace: Bool
    ) {
        let limit = Self.maximumInputBytes
        guard (payload.plainText?.utf8.count ?? 0) <= limit,
              (payload.html?.count ?? 0) <= limit,
              (payload.richText?.count ?? 0) <= limit else {
            throw TextIngestionError.inputTooLarge(limit: limit)
        }
        guard options.isEnabled else {
            return try rawPassthrough(payload)
        }

        let parsed: (text: String, sourceFormat: String, removedCodeBlocks: Int)

        let plainText = payload.plainText.flatMap { text in
            sanitize(text).isEmpty ? nil : text
        }
        // Browser-provided plain text reflects CSS layout more reliably than
        // fragment HTML. A matching copy is raw HTML rather than a fallback.
        let plainTextMirrorsHTML = plainText.map { text in
            payload.html.flatMap(decodeHTMLSource).map {
                sanitize($0) == sanitize(text)
            } ?? false
        } ?? false
        if let plainText,
           (payload.html == nil
               || (options.stripHTML && !plainTextMirrorsHTML)) {
            parsed = cleanPlainText(plainText)
        } else if let html = payload.html {
            guard let raw = decodeHTMLSource(html) else {
                throw TextIngestionError.invalidRepresentation
            }
            parsed = cleanHTML(raw)
        } else if let richText = payload.richText {
            parsed = (try cleanRichText(richText), "Rich text", 0)
        } else if let plainText {
            parsed = cleanPlainText(plainText)
        } else {
            throw TextIngestionError.noReadableText
        }

        let normalized = normalize(parsed.text)
        return (
            text: normalized,
            sourceFormat: parsed.sourceFormat,
            removedCodeBlocks: parsed.removedCodeBlocks,
            normalizedWhitespace: normalized != parsed.text
        )
    }

    private func rawPassthrough(_ payload: TextSourcePayload) throws -> (
        text: String,
        sourceFormat: String,
        removedCodeBlocks: Int,
        normalizedWhitespace: Bool
    ) {
        if let plainText = payload.plainText {
            return (
                sanitize(plainText),
                "Plain text",
                0,
                false
            )
        }
        if let html = payload.html,
           let raw = decodeHTMLSource(html) {
            return (sanitize(raw), "HTML", 0, false)
        }
        if let richText = payload.richText {
            return (sanitize(try cleanRichText(richText)), "Rich text", 0, false)
        }
        throw TextIngestionError.noReadableText
    }

    private func sanitize(_ input: String) -> String {
        input
            .replacing("\r\n", with: "\n")
            .replacing("\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cleanHTML(_ source: String) -> (
        text: String,
        sourceFormat: String,
        removedCodeBlocks: Int
    ) {
        let cleaned = HTMLTextExtractor(options: options).extract(source)
        return (cleaned.text, "HTML", cleaned.removedCodeBlocks)
    }

    private func cleanPlainText(_ input: String) -> (
        text: String,
        sourceFormat: String,
        removedCodeBlocks: Int
    ) {
        let detectionInput = sanitize(input)

        let hasFences = detectionInput.range(
            of: #"(?m)^[ \t]*(`{3,}|~{3,})"#,
            options: .regularExpression
        ) != nil

        // Code examples may contain HTML. Classify their enclosing fences first.
        if !hasFences, looksLikeHTML(detectionInput) {
            return cleanHTML(input)
        }

        if hasFences || looksLikeMarkdown(detectionInput) {
            if options.stripMarkdown {
                let stripped = stripMarkdownBlocks(from: detectionInput)
                let parsed = parseMarkdown(stripped.text)
                return (parsed, "Markdown", stripped.removedCodeBlocks)
            }
            if options.stripCodeBlocks {
                let stripped = removeCodeBlocks(from: detectionInput)
                return (stripped.text, "Markdown", stripped.removedCodeBlocks)
            }
        }

        return (input, "Plain text", 0)
    }

    private func parseMarkdown(_ input: String) -> String {
        var fence: String?
        return input.components(separatedBy: "\n").map { line in
            if let open = fence {
                if closesFence(line, openedBy: open) { fence = nil }
                // Code removal is off: preserve its contents verbatim.
                return line
            }
            if let open = openingFence(in: line) {
                fence = open
                return line
            }
            return cleanMarkdownLine(line)
        }.joined(separator: "\n")
    }

    private func cleanMarkdownLine(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.allSatisfy({ $0 == "=" }) { return "" }
        if let first = trimmed.first, "-*_".contains(first) {
            let markers = trimmed.filter { !$0.isWhitespace }
            if markers.count >= 3 && markers.allSatisfy({ "-*_".contains($0) }) { return "" }
        }
        var working = trimmed
        var prefix = ""
        if let bullet = working.range(
            of: #"^([-*+•]|\d+[.)])\s+"#,
            options: .regularExpression
        ) {
            prefix = String(working[bullet])
            working.removeSubrange(bullet)
        }
        working = replacingMatches(in: working, pattern: #"^#{1,6}\s+"#, with: "")
        working = replacingMatches(in: working, pattern: #"^>\s?"#, with: "")
        return prefix + cleanMarkdownCodeSpans(working)
    }

    private func cleanMarkdownCodeSpans(_ input: String) -> String {
        guard input.contains("`") else { return cleanMarkdownInline(input) }
        // Record the last run of each width so unmatched delimiters never
        // trigger a search through the rest of the line.
        var runs: [(range: Range<String.Index>, width: Int)] = []
        var lastRun: [Int: Int] = [:]
        var remaining = input[...]
        while let start = remaining.firstIndex(of: "`") {
            let run = remaining[start...].prefix { $0 == "`" }
            let width = run.utf8.count
            lastRun[width] = runs.count
            runs.append((start..<run.endIndex, width))
            remaining = remaining[run.endIndex...]
        }

        var output = ""
        var cursor = input.startIndex
        var index = 0
        while index < runs.count {
            let opening = runs[index]
            index += 1
            guard let last = lastRun[opening.width], last >= index,
                  input[..<opening.range.lowerBound].last != "\\" else { continue }
            while runs[index].width != opening.width { index += 1 }
            let closing = runs[index].range
            output += cleanMarkdownInline(String(input[cursor..<opening.range.lowerBound]))
            output += input[opening.range.upperBound..<closing.lowerBound]
            cursor = closing.upperBound
            index += 1
        }
        output += cleanMarkdownInline(String(input[cursor...]))
        return output
    }

    // Consume each label and destination once, even for incomplete copies.
    private func markdownLabels(in input: String, imagesOnly: Bool = false) -> String? {
        var remaining = input[...]
        var cursor = input.startIndex
        var output = ""
        while let start = remaining.firstIndex(of: "["),
              let end = remaining[start...].firstIndex(of: "]") {
            remaining = remaining[end...].dropFirst()
            guard remaining.first == "(" else { continue }
            remaining = remaining.dropFirst()
            guard let close = remaining.firstIndex(of: ")") else { break }
            let destination = remaining[..<close]
            remaining = remaining[close...].dropFirst()
            guard !destination.isEmpty,
                  let open = input[start..<end].lastIndex(of: "[") else { continue }
            let label = input[open..<end].dropFirst()
            var prefix = input[cursor..<open]
            if prefix.last == "!" {
                prefix = prefix.dropLast()
            } else if imagesOnly || label.isEmpty {
                continue
            }
            output += prefix
            output += label
            cursor = remaining.startIndex
        }
        guard cursor != input.startIndex else { return nil }
        output += input[cursor...]
        return output
    }

    private func cleanMarkdownInline(_ input: String) -> String {
        // Collapse image descriptions first so a surrounding link can use
        // that description as its label in the second pass.
        var working = input
        if input.contains("![") {
            working = markdownLabels(in: input, imagesOnly: true) ?? input
        }
        working = markdownLabels(in: working) ?? working
        working = replacingMatches(in: working, pattern: #"(?<!\\)\*\*([^*]+)(?<!\\)\*\*"#, with: "$1")
        working = replacingMatches(
            in: working,
            pattern: #"(?<![\w\\])__([^_]+)(?<!\\)__(?!\w)"#,
            with: "$1"
        )
        working = replacingMatches(in: working, pattern: #"(?<!\\)\*([^*]+)(?<!\\)\*"#, with: "$1")
        working = replacingMatches(
            in: working,
            pattern: #"(?<![\w\\])_([^_]+)(?<!\\)_(?!\w)"#,
            with: "$1"
        )
        working = replacingMatches(in: working, pattern: #"(?<!\\)~~([^~]+)(?<!\\)~~"#, with: "$1")
        return working
    }

    private func cleanRichText(_ data: Data) throws -> String {
        let options: [NSAttributedString.DocumentReadingOptionKey: Any] = [
            .documentType: NSAttributedString.DocumentType.rtf
        ]
        return try NSAttributedString(
            data: data,
            options: options,
            documentAttributes: nil
        ).string
    }

    private func decodeHTMLSource(_ data: Data) -> String? {
        let encodings: [String.Encoding] = [
            .utf8,
            .utf16,
            .utf32,
            .windowsCP1252,
            .isoLatin1
        ]
        return encodings.lazy.compactMap { encoding in
            String(data: data, encoding: encoding)
        }.first
    }

    private func stripMarkdownBlocks(from input: String) -> (
        text: String,
        removedCodeBlocks: Int
    ) {
        var working = input
        if working.hasPrefix("---\n"),
           let range = working.range(of: "\n---\n", range: working.index(
               working.startIndex,
               offsetBy: 4
           )..<working.endIndex) {
            working.removeSubrange(working.startIndex..<range.upperBound)
        }
        guard options.stripCodeBlocks else {
            return (working, 0)
        }
        return removeCodeBlocks(from: working)
    }

    private func removeCodeBlocks(from input: String) -> (
        text: String,
        removedCodeBlocks: Int
    ) {
        var fence: String?
        var count = 0
        var lines: [String] = []
        for line in input.components(separatedBy: "\n") {
            if let open = fence {
                if closesFence(line, openedBy: open) {
                    fence = nil
                    lines.append("")
                }
            } else if let open = openingFence(in: line) {
                fence = open
                count += 1
                lines.append("")
            } else {
                lines.append(line)
            }
        }
        return (lines.joined(separator: "\n"), count)
    }

    private func openingFence(in line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first == "`" || first == "~" else {
            return nil
        }
        let fence = trimmed.prefix(while: { $0 == first })
        return fence.count >= 3 ? String(fence) : nil
    }

    private func closesFence(_ line: String, openedBy fence: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.utf8.count >= fence.utf8.count && trimmed.allSatisfy { $0 == fence.first }
    }

    private func normalize(_ input: String) -> String {
        let canonical = input.precomposedStringWithCanonicalMapping
            .replacing("\r\n", with: "\n")
            .replacing("\r", with: "\n")
            .replacing("\u{2029}", with: "\n\n")
            .replacing("\u{2028}", with: "\n")
            .replacing("\u{0085}", with: "\n")
            .replacing("\u{000C}", with: "\n\n")
            .replacing("\u{000B}", with: "\n")

        var value: String
        if options.stripSpecialCharacters {
            let allowedControls = CharacterSet.newlines.union(.whitespaces)
            let withoutControls = canonical.unicodeScalars.filter { scalar in
                !CharacterSet.controlCharacters.contains(scalar)
                    || allowedControls.contains(scalar)
            }
            value = String(String.UnicodeScalarView(withoutControls))
                // Common clipboard artifacts that are neither spoken nor visible.
                .replacing("\u{00AD}", with: "")
                .replacing("\u{200B}", with: "")
                .replacing("\u{2060}", with: "")
                .replacing("\u{FEFF}", with: "")
                .replacing("\u{FFFC}", with: " ")
        } else {
            value = canonical
        }
        guard options.normalizeWhitespace else {
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        value = replacingMatches(
            in: value,
            pattern: #"[\p{Zs}\t]+"#,
            with: " "
        )
        value = replacingMatches(
            in: value,
            pattern: #"[ \t]*\n[ \t]*"#,
            with: "\n"
        )
        value = replacingMatches(
            in: value,
            pattern: #"\n+"#,
            with: "\n"
        )
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func looksLikeHTML(_ text: String) -> Bool {
        text.range(
            of: #"<(html|body|p|div|article|section|h[1-6]|ul|ol|li|br|table|pre)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private func looksLikeMarkdown(_ text: String) -> Bool {
        text.range(
            of: #"(?m)^(#{1,6}\s|[-*+]\s|>\s|```|~~~)|\*[^*\n]+\*|(?<!\w)_{1,2}[^_\n]+_{1,2}(?!\w)|~~[^~\n]+~~|`[^`\n]+`"#,
            options: .regularExpression
        ) != nil || markdownLabels(in: text) != nil
    }

    private func replacingMatches(
        in input: String,
        pattern: String,
        with template: String
    ) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else {
            return input
        }
        return expression.stringByReplacingMatches(
            in: input,
            range: NSRange(input.startIndex..., in: input),
            withTemplate: template
        )
    }
}

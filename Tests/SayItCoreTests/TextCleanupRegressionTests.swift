import Foundation
import Testing
@testable import SayItCore

@Suite("Text cleanup regressions")
struct TextCleanupRegressionTests {
    @Test("Comments between non-ASCII characters preserve every word")
    func repeatedHTMLComments() async throws {
        let cleaner = TextCleaner()
        for count in [4_000, 8_000] {
            let html = Data(String(repeating: "é<!-- -->", count: count).utf8)
            let result = try await cleaner.ingest(.init(source: .clipboard, html: html))
            #expect(result.text == String(repeating: "é", count: count))
        }
    }

    @Test("A trailing null in a hidden start tag does not reveal its text")
    func trailingNullInHiddenStartTag() async throws {
        let samples = [
            "<script\u{0}>SECRET</script><p>Read</p>",
            "<script\u{0} >SECRET</script><p>Read</p>",
            "<style\u{0}>SECRET</style><p>Read</p>",
            "<head\u{0}><title>SECRET</title></head><p>Read</p>",
            "<SCRIPT\u{0}>SECRET</script><p>Read</p>",
            "<noscript\u{0}>SECRET</noscript><p>Read</p>",
            "<iframe\u{0}>SECRET</iframe><p>Read</p>",
            "<object\u{0}>SECRET</object><p>Read</p>",
            "<template\u{0}>SECRET</template><p>Read</p>",
            "<canvas\u{0}>SECRET</canvas><p>Read</p>",
            "<svg\u{0}><text>SECRET</text></svg><p>Read</p>"
        ]
        for html in samples {
            let result = try await TextCleaner().ingest(
                .init(source: .clipboard, html: Data(html.utf8))
            )
            #expect(result.text == "Read")
        }
    }

    @Test("A self-closing hidden tag skips through its end tag and no further")
    func selfClosingHiddenTagSkipsThroughEndTag() async throws {
        let samples = [
            "<script/>SECRET</script><p>Read</p>",
            "<script />SECRET</script><p>Read</p>",
            "<script src=\"x\"/>SECRET</script><p>Read</p>",
            "<Script/>SECRET</script><p>Read</p>",
            "<style/>SECRET</style><p>Read</p>",
            "<svg/>SECRET</svg><p>Read</p>",
            "<iframe/>SECRET</iframe><p>Read</p>",
            "<head/>SECRET</head><p>Read</p>",
            "<noscript/>SECRET</noscript><p>Read</p>",
            "<template/>SECRET</template><p>Read</p>",
            "<object/>SECRET</object><p>Read</p>",
            "<canvas/>SECRET</canvas><p>Read</p>",
            "<script\u{0}/>SECRET</script><p>Read</p>",
            "<script/><p>Read</p>",
            "<svg/><svg></svg><p>Read</p>",
            "<iframe/><p>Read</p>"
        ]
        for html in samples {
            let result = try await TextCleaner().ingest(
                .init(source: .clipboard, html: Data(html.utf8))
            )
            #expect(result.text == "Read")
        }
    }

    @Test
    func keepsVisibleBody() async throws {
        for html in [
            "<head><title>Title</title><body><p>Read</p>",
            "<svg/><p>Read</p>",
            #"<script>const str = "<!--";</script><p>Read</p>"#
        ] {
            let result = try await TextCleaner().ingest(.init(source: .clipboard, html: Data(html.utf8)))
            #expect(result.text == "Read")
        }
    }

    @Test
    func skipsNestedGraphics() async throws {
        let html = "<p>Before.</p><svg><svg></svg><text>Hidden</text></svg><p>After.</p>"
        let result = try await TextCleaner().ingest(.init(source: .clipboard, html: Data(html.utf8)))
        #expect(result.text == "Before.\nAfter.")
    }

    @Test
    func speaksLinkedImageAltText() async throws {
        let result = try await TextCleaner().ingest(
            .init(source: .clipboard, plainText: "[![Logo](image.png)](project)")
        )
        #expect(result.text == "Logo")
    }

    @Test
    func decodesNamedEntities() async throws {
        let html = "<p>Caf&eacute; &pound;2</p>"
        let result = try await TextCleaner().ingest(.init(source: .clipboard, html: Data(html.utf8)))
        #expect(result.text == "Café £2")
    }

    @Test("Raw Markdown over one MiB is refused even when cleanup would leave one letter")
    func rejectsOversizedMarkup() async throws {
        let limit = 1_048_576
        let heading = "# A" + String(repeating: " ", count: limit - 3)
        let cleaner = TextCleaner()
        let accepted = try await cleaner.ingest(.init(source: .clipboard, plainText: heading))
        #expect(accepted.text == "A")
        await #expect(throws: TextIngestionError.inputTooLarge(limit: limit)) {
            try await cleaner.ingest(.init(source: .clipboard, plainText: heading + " "))
        }
    }

    @Test("The byte limit covers all supplied formats before format selection or passthrough")
    func limitsRawRepresentations() async {
        let limit = 1_048_576
        let oversized = Data(repeating: 32, count: limit + 1)
        for payload in [
            TextSourcePayload(source: .clipboard, html: oversized, plainText: "Short"),
            TextSourcePayload(source: .clipboard, richText: oversized, plainText: "Short"),
            TextSourcePayload(source: .clipboard, plainText: String(repeating: "é", count: limit / 2 + 1))
        ] {
            for enabled in [true, false] {
                let cleaner = TextCleaner(options: .init(isEnabled: enabled))
                await #expect(throws: TextIngestionError.inputTooLarge(limit: limit)) {
                    try await cleaner.ingest(payload)
                }
            }
        }
    }

    @Test("Incomplete markup stays literal alongside complete tags, links and code spans")
    func incompleteMarkup() async throws {
        let cleaner = TextCleaner()
        let brackets = String(repeating: "[", count: 8_192)
        let markdown = "Read \(brackets)[label](local) and ``a`b``."
        let spoken = try await cleaner.ingest(.init(source: .clipboard, plainText: markdown))
        #expect(spoken.text == "Read \(brackets)label and a`b.")

        let angles = String(repeating: "<", count: 8_192)
        let html = Data("<p>Read</p>\(angles)".utf8)
        let extracted = try await cleaner.ingest(.init(source: .clipboard, html: html))
        #expect(extracted.text == "Read\n\(angles)")
    }

    @Test("Whitespace cleanup never guesses spaces inside technical tokens")
    func preservesTechnicalTokens() async throws {
        let text = "file.Name v1.Beta https://example.test/Some.Path?q=Next!Value U.S.A. First.Next!Another?Last"
        let result = try await TextCleaner().ingest(.init(source: .clipboard, plainText: text))
        #expect(result.text == text)
    }

    @Test("Intentional single newlines remain intact")
    func preservesSourceBreaks() async throws {
        let text = "This is interesting, but\nit’s a smaller derivative.\n- First item\n- Second item"
        let result = try await TextCleaner().ingest(.init(source: .clipboard, plainText: text))
        #expect(result.text == text)
    }

    @Test("Standalone inline Markdown is recognized", arguments: [
        ("Only *italic*.", "Only italic."),
        ("Only _italic_ and __bold__.", "Only italic and bold."),
        ("Only ~~deleted~~.", "Only deleted."),
        ("Use `file.Name`.", "Use file.Name."),
        ("Use `**literal**`.", "Use **literal**."),
        ("Use `[label](url)`.", "Use [label](url)."),
        ("Use ``a`b``.", "Use a`b.")
    ])
    func inlineMarkdown(example: (String, String)) async throws {
        let result = try await TextCleaner().ingest(.init(source: .clipboard, plainText: example.0))
        #expect(result.text == example.1)
        #expect(result.cleanupSummary.sourceFormat == "Markdown")
        let unchanged = try await TextCleaner(options: .init(stripMarkdown: false)).ingest(
            .init(source: .clipboard, plainText: example.0)
        )
        #expect(unchanged.text == example.0)
    }

    @Test("Fenced HTML is code rather than an HTML document", arguments: [true, false])
    func removesFencedHTML(stripMarkdown: Bool) async throws {
        let text = "Before.\n```html\n<p>example</p>\n```\nAfter."
        let result = try await TextCleaner(options: .init(stripMarkdown: stripMarkdown)).ingest(
            .init(source: .clipboard, plainText: text)
        )
        #expect(result.text == "Before.\nAfter.")
        #expect(result.cleanupSummary.removedCodeBlocks == 1)
    }

    @Test("Code removal handles longer fences, nested shorter fences, and unfinished copies")
    func fenceLengths() async throws {
        let text = "Before.\n````html\n```\n<p>example</p>\n```\n````\nBetween.\n~~~swift\nunfinished"
        let result = try await TextCleaner().ingest(.init(source: .clipboard, plainText: text))
        #expect(result.text == "Before.\nBetween.")
        #expect(result.cleanupSummary.removedCodeBlocks == 2)
    }

    @Test("Disabling code removal preserves fenced content literally")
    func preservesFencedCode() async throws {
        let text = "Before.\n```html\n<p>**literal**</p>\n```\nAfter."
        let result = try await TextCleaner(options: .init(stripCodeBlocks: false)).ingest(
            .init(source: .clipboard, plainText: text)
        )
        #expect(result.text == text)
        #expect(result.cleanupSummary.removedCodeBlocks == 0)
    }

    @Test("HTML code blocks are removed, inline code is retained, and counts are reported")
    func htmlCode() async throws {
        let html = Data("<p>Before <code>file.Name</code>.</p><pre><code>do_not_read()</code></pre><p>After.</p>".utf8)
        let result = try await TextCleaner().ingest(.init(source: .clipboard, html: html))
        #expect(result.text == "Before file.Name.\nAfter.")
        #expect(result.cleanupSummary.removedCodeBlocks == 1)
        let kept = try await TextCleaner(options: .init(stripCodeBlocks: false)).ingest(
            .init(source: .clipboard, html: html)
        )
        #expect(kept.text == "Before file.Name.\ndo_not_read()\nAfter.")
        #expect(kept.cleanupSummary.removedCodeBlocks == 0)
    }

    @Test("HTML code removal is independent of stripping HTML tags")
    func removesCodeWithoutStrippingHTML() async throws {
        let html = "<p>Before.</p><pre><code>do_not_read()</code></pre><p>After.</p>"
        let cleaner = TextCleaner(options: .init(stripHTML: false))
        for payload in [
            TextSourcePayload(source: .clipboard, html: Data(html.utf8)),
            TextSourcePayload(source: .clipboard, plainText: html)
        ] {
            let result = try await cleaner.ingest(payload)
            #expect(result.text == "<p>Before.</p><br><br><p>After.</p>")
            #expect(result.cleanupSummary.removedCodeBlocks == 1)
        }
    }

    @Test("Escaped delimiters and identifiers stay literal alongside Markdown")
    func literalDelimiters() async throws {
        let text = #"**Title** file_name \*literal\* \_literal\_ unmatched`"#
        let result = try await TextCleaner().ingest(.init(source: .clipboard, plainText: text))
        #expect(result.text == #"Title file_name \*literal\* \_literal\_ unmatched`"#)
    }

    @Test("Local HTML extraction preserves exact block boundaries")
    func htmlBoundaries() async throws {
        let html = Data("<p>First.</p><ul><li>One</li><li>Two</li></ul><table><tr><td>Left</td><td>Right</td></tr></table><p>Last<br>line.</p>".utf8)
        let result = try await TextCleaner().ingest(.init(source: .clipboard, html: html))
        #expect(result.text == "First.\nOne\nTwo\nLeft Right\nLast\nline.")
    }

    @Test("HTML data and pasted markup decode entities once and skip non-readable content")
    func localHTML() async throws {
        let html = """
        <p title="a > b">Read &amp;lt; &#x41; &#66; &amp; &copy;.</p>
        <!-- comment --><style>body { color: red }</style><script>ignored</script>
        <p>Last&nbsp;line.</p>
        """
        for payload in [
            TextSourcePayload(source: .clipboard, html: Data(html.utf8)),
            TextSourcePayload(source: .clipboard, plainText: html)
        ] {
            let result = try await TextCleaner().ingest(payload)
            #expect(result.text == "Read &lt; A B & ©.\nLast line.")
        }
    }

    @Test("Unrecognized and incomplete entities stay literal before a valid reference")
    func preservesInvalidEntities() async throws {
        let html = Data("<p>&unknown; &#x110000; &unfinished and &amp;.</p>".utf8)
        let result = try await TextCleaner().ingest(.init(source: .clipboard, html: html))
        #expect(result.text == "&unknown; &#x110000; &unfinished and &.")
    }

    @Test("Cleanup disabled leaves markup untouched")
    func disabledCleanup() async throws {
        let text = "```html\n<p>**literal**</p>\n```"
        let result = try await TextCleaner(options: .init(isEnabled: false)).ingest(
            .init(source: .clipboard, plainText: text)
        )
        #expect(result.text == text)
    }
}

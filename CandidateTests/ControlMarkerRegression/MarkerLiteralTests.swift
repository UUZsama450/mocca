@main
enum MarkerLiteralTests {
    static var checks = 0
    static let candidate = SearchImageCandidate(id: "img_1", title: "cat", url: "https://example.invalid/cat.png", sourceURL: nil)
    static let search = #"<ks-image>{"id":"img_1"}</ks-image>"#
    static let placeholder = #"<ks-image>{"id":"IMAGE_ID"}</ks-image>"#
    static let generated = #"<kg>{"prompt":"draw a kitten","reference_images":[]}</kg>"#
    static let reaction = "<!--mocca-reaction:❤️-->"
    static let citation = "[citation](1:source)"

    static func equal<T: Equatable>(_ actual: T, _ expected: T, _ name: String) {
        checks += 1
        if actual != expected { fatalError("\(name)\nEXPECTED: \(expected)\nACTUAL: \(actual)") }
    }

    static func final(_ raw: String) -> String {
        let reaction = AIMessageReactionCodec.parse(raw)
        let image = ExternalImageGenerationCodec.parse(reaction.content)
        return SearchImageSelectionCodec.parse(image.displayText, candidates: [candidate]).displayText
    }

    static func main() throws {
        let sources = [MessageCitationSource(index: 1, providerID: "source", title: "Example", url: URL(string: "https://example.invalid/")!)]
        let markers = [search, placeholder, generated, reaction, "<!--kelivo-reaction:👍-->", citation]
        for marker in markers {
            let literals = [
                "```markdown\n\(marker)\n```",
                "````markdown\n```\n\(marker)\n```\n````",
                "~~~text\n\(marker)\n~~~",
                "```markdown\r\n\(marker)\r\n\r\n\r\nend\r\n```\r\n",
                "`\(marker)`", "``one ` tick \(marker)``",
                "示例 👨‍👩‍👧‍👦 e\u{301} `\(marker)` 保留",
                "> ```text\n> \(marker)\n> ```",
                "- ```text\n  \(marker)\n  ```",
                "1. ~~~text\n   \(marker)\n   ~~~",
                "    \(marker)", "\t\(marker)",
                "```markdown\n\(marker)",
                "\\\(marker)", "`\(marker)"
            ]
            for (index, text) in literals.enumerated() {
                equal(final(text), text, "literal pipeline \(index): \(marker)")
                equal(ExternalImageGenerationCodec.parse(text).requests.count, 0, "literal does not generate images")
                equal(SearchImageSelectionCodec.parse(text, candidates: [candidate]).requests.count, 0, "literal does not select images")
                equal(AIMessageReactionCodec.parse(text).reaction, nil, "literal does not react")
                equal(CitationMarkupResolver.prepare(text, citationSources: sources).markdown, text, "literal citation markup")
                equal(CitationMarkupResolver.prepare(text, citationSources: sources).tokens.count, 0, "literal citation tokens")
            }
        }

        let harness = StreamingHarness()
        let messageID = UUID()
        harness.reactionRequestedMessageIDs.insert(messageID)
        harness.searchImageCandidatesByMessageID[messageID] = [candidate]
        for marker in markers {
            for text in ["```markdown\n\(marker)\n```", "``\(marker)``", "~~~\n\(marker)\n~~~"] {
                for length in 3...text.count {
                    let prefix = String(text.prefix(length))
                    equal(harness.filteredStreamingDisplayText(prefix, messageID: messageID), prefix, "stream prefix \(length): \(text)")
                    equal(SearchImageSelectionCodec.parse(prefix, candidates: [candidate]).requests.count, 0, "stream does not download literal images")
                    equal(ExternalImageGenerationCodec.parse(prefix).requests.count, 0, "stream does not generate from literal")
                }
            }
        }

        for text in [placeholder, #"<ks-image>{"id":"unknown"}</ks-image>"#, "<ks-image>{not-json}</ks-image>", "<ks-image>"] {
            equal(SearchImageSelectionCodec.parse(text, candidates: [candidate]).displayText, text, "unresolved search preserved")
            equal(SearchImageSelectionCodec.stripForDisplay(text), text, "no image context preserves text")
        }
        equal(SearchImageSelectionCodec.stripForDisplay(placeholder, candidates: [candidate]), placeholder, "complete invalid marker stays visible")
        for text in ["<kg>{not-json}</kg>", #"<kg>{"prompt":" "}</kg>"#, "<kg>", "<!--mocca-reaction:EMOJI-->", "<!--mocca-reaction:"] {
            equal(final(text), text, "invalid or incomplete final content preserved")
        }

        let selected = SearchImageSelectionCodec.parse("alpha " + search + " omega", candidates: [candidate])
        equal(selected.displayText, "alpha  omega", "real search marker consumed")
        equal(selected.requests.map(\.candidate.id), [candidate.id], "real search selected")
        equal(selected.requests.first?.textOffsetUTF8, 6, "inline image offset")
        let prefix = "示例 `\(search)`\n\n正文 👨‍👩‍👧‍👦"
        let mixed = SearchImageSelectionCodec.parse(prefix + "\n\n" + search + "\n\n尾部", candidates: [candidate])
        equal(mixed.displayText, prefix + "\n\n尾部", "mixed literal and directive")
        equal(mixed.requests.first?.textOffsetUTF8, prefix.utf8.count, "Unicode image placement preserved")
        let many = (1...6).map { SearchImageCandidate(id: "img_\($0)", title: "", url: "https://example.invalid/\($0)", sourceURL: nil) }
        let repeated = (["img_1", "img_1", "img_2", "img_3", "img_4", "img_5", "img_6"]).map { "<ks-image>{\"id\":\"\($0)\"}</ks-image>" }.joined(separator: "\n")
        equal(SearchImageSelectionCodec.parse(repeated, candidates: many).requests.map(\.candidate.id), ["img_1", "img_2", "img_3", "img_4"], "deduplication and four-image limit")

        let generatedResult = ExternalImageGenerationCodec.parse("before\n\n" + generated + "\n\nafter")
        equal(generatedResult.requests.first?.prompt, "draw a kitten", "real generation request")
        equal(generatedResult.requests.first?.referenceImageIDs, [], "reference selection retained")
        equal(generatedResult.displayText, "before\n\nafter", "real generation hidden")
        equal(ExternalImageGenerationCodec.parse(#"<kg>{"prompt":"draw `cat`"}</kg>"#).requests.count, 1, "backticks inside JSON prompt")
        equal(ExternalImageGenerationCodec.parse(#"<kg>{"prompt":"draw","reference_images":"invalid"}</kg>"#).requests.first?.invalidReferenceSelection, true, "reference validation retained")
        equal(AIMessageReactionCodec.parse("hello " + reaction).reaction, "❤️", "real reaction works")
        equal(AIMessageReactionCodec.parse("hello " + reaction).content, "hello", "real reaction hidden")
        equal(AIMessageReactionCodec.stripForDisplay("hello <!--mocca-reaction:"), "hello", "partial reaction hidden during stream")
        equal(ExternalImageGenerationCodec.stripForDisplay("hello <kg>{\"prompt\":"), "hello", "partial generation hidden during stream")
        equal(SearchImageSelectionCodec.stripForDisplay("hello <ks-image>{", candidates: [candidate]), "hello ", "partial search hidden during stream")
        equal(CitationMarkupResolver.prepare("fact " + citation, citationSources: sources).tokens.count, 1, "real citation rendered")
        equal(CitationMarkupResolver.prepare("`" + citation + "` and " + citation, citationSources: sources).tokens.count, 1, "mixed citation example")

        let codeAfterReaction = "```text\n\n\n  intact  \n```\n"
        equal(AIMessageReactionCodec.parse(reaction + codeAfterReaction).content, reaction + codeAfterReaction, "mid-message marker and following code remain verbatim")
        equal(AIMessageReactionCodec.parse(codeAfterReaction + reaction).content, codeAfterReaction, "footer cleanup preserves preceding code")
        equal(final("```text\n" + search + "\n```\n" + generated), "```text\n" + search + "\n```\n", "generation cleanup preserves preceding code")
        equal(SearchImageSelectionCodec.parse("```text\n" + search + "\n```\n" + search, candidates: [candidate]).requests.count, 1, "directive after closed example")
        equal(final("text `example\\`\n" + generated), "text `example\\`", "backslash does not escape a code-span closing tick")
        equal(final("\\`literal " + generated), "\\`literal", "escaped backtick does not open code")

        for text in [
            "```text\n  a  \n\n\n  b  \n```\n",
            "    a\n\n\n    b\n",
            "`a\r\nb`",
            "```text\n\n\n<kg>\n\n",
            "```text\n  a  \n\n\n  b  \n```"
        ] {
            equal(ExternalImageGenerationCodec.cleanedDisplayText(text), text, "code whitespace unchanged")
            equal(final(text), text, "code whitespace through pipeline")
        }
        equal(ExternalImageGenerationCodec.cleanedDisplayText("  before\n\n\n\nafter  "), "before\n\nafter", "ordinary prose cleanup retained")
        let document = "```markdown\n" + markers.joined(separator: "\n\n\n") + "\n```"
        let data = try JSONEncoder().encode(final(document))
        equal(try JSONDecoder().decode(String.self, from: data), document, "saved/reloaded content retains original examples")
        let copyCode = "\n\n  " + markers.joined(separator: "\n\n\n") + "\n\n"
        equal(CodeCopyHarness(code: copyCode).displayCode, copyCode, "actual code widget display/copy source retains boundary blank lines")
        equal(MarkdownMathSyntax.prepare("`$x$` and $y$").tokens.count, 1, "existing math literal protection")
        equal(MarkdownMathSyntax.prepare("```tex\n$x$\n```").tokens.count, 0, "existing math fenced protection")
        let previousChecks = checks
        try checkReactionsAndTools()
        print("MARKER_LITERAL_TESTS=PASS existing=\(previousChecks) added=\(checks - previousChecks) total=\(checks)")
    }
}

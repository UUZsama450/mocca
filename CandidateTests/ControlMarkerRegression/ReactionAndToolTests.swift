extension MarkerLiteralTests {
    static func checkReactionsAndTools() throws {
        let stream = StreamingHarness()
        let id = UUID()
        stream.searchImageCandidatesByMessageID[id] = [candidate]
        stream.reactionRequestedMessageIDs.insert(id)
        let face = "收到啦 (´；ω；`)"
        let emoji = "🤣"
        let footer = "<!--mocca-reaction:\(emoji)-->"
        let sources = [MessageCitationSource(index: 1, providerID: "source", title: "来源", url: URL(string: "https://example.invalid")!)]
        let bodies = [
            face, "（´・ω・`）", "颜文字 (；´Д` )", "【´▽`】", "「´▽`」", "〔´▽`〕", "( ´；ω； ` )",
            "截图颜文字 (*´▽`*)♪", "截图变体 (*´∇`*)♪", "(*´ω`*)", "（*´▽`*）",
            "晚安 (๑´ڡ`๑)💕", "第一段。\n\n第二段。🫂",
            "(`・ω・´)", "( `ω´ )", "(🥳`)", "(>_<`)", "（`🥺）",
            "普通文字", "👍🏽 ❤️‍🔥 👩🏽‍💻 👨‍👩‍👧‍👦 🇨🇳 1️⃣ e\u{301}", "你好 \u{2067}مرحبا\u{2069}。",
            "1 < 2 && 3 > 1；$x$ **强调**", "全角（｀・ω・´）", "弯引号 ’‘ 和重音 ´",
            "这段 `let x = 2` 有代码", "反斜杠 \\` 也算正文", "多段\n\n" + face,
            "前面 `行内代码` 后面是 " + face, "问号？？\t…"
        ]
        // Keep a punctuation-shaped mouth from opening a code span. Exercise
        // both the stream filter and final storage with and without spacing.
        let hearts = "<!--mocca-reaction:💕-->"
        // A separate final paragraph works without guessing the shape of
        // the preceding face. Do not trim the preceding paragraph twice.
        for body in ["(*´︶`*)ﾉ🌙💕", "陌生 ` 文字", "(˶ᵔ ᵕ `˶)～💕", "晚安  ", "```swift\nlet x = 2\n```"] {
            for separator in ["\n\n", "\r\n\r\n", "\n \n", "\n\n  "] {
                let raw = body + separator + hearts
                let expected = AIMessageReactionResult(content: body, reaction: "💕")
                equal(AIMessageReactionCodec.parse(raw), expected, "standalone reaction paragraph")
                equal(AIMessageReactionCodec.parse(raw, isStreaming: true), expected, "standalone live reaction")
                equal(AIMessageReactionCodec.parse(raw, enabled: false).content, raw, "disabled preserves separator")
                for n in 1..<hearts.count {
                    let partial = body + separator + hearts.prefix(n)
                    equal(AIMessageReactionCodec.parse(partial).reaction, nil, "partial never commits")
                    let shown = stream.filteredStreamingDisplayText(partial, messageID: id)
                    let visible = stream.filteredStreamingDisplayText(body, messageID: id)
                    equal(shown.trimmingCharacters(in: .whitespacesAndNewlines),
                          visible.trimmingCharacters(in: .whitespacesAndNewlines), "no partial marker flash")
                }
            }
        }
        for prefix in ["```json\n\n", "~~~\n\n", "正文\n\n    ", "正文\n\n\\", "<kg>{\"input\":\""] {
            let raw = prefix + hearts
            equal(AIMessageReactionCodec.parse(raw), AIMessageReactionResult(content: raw, reaction: nil),
                  "a literal marker still cannot issue a reaction")
        }
        for face in ["(*´︶`*)ﾉ", "（*´︶`*）", "(´︶`)", "(*´﹀`*)", "(*´⌣`*)"] {
            let body = "早安 (´･ω･`)\n\n宝宝说话 " + face + "🌙💕"
            for gap in ["", " ", "\n"] {
                let raw = body + gap + hearts
                equal(AIMessageReactionCodec.parse(raw), AIMessageReactionResult(content: body, reaction: "💕"), "heart after accent face")
                for cut in 1...hearts.count {
                    let shown = stream.filteredStreamingDisplayText(body + gap + hearts.prefix(cut), messageID: id)
                    equal(shown.trimmingCharacters(in: .whitespacesAndNewlines), body, "hidden partial reaction after face")
                }
            }
            for literal in ["`" + hearts + "`", "`example " + hearts, "\\" + hearts, "\n```html\n" + hearts] {
                let text = body + " " + literal
                equal(AIMessageReactionCodec.parse(text), AIMessageReactionResult(content: text, reaction: nil), "literal after face")
            }
        }
        equal(AIMessageReactionCodec.parse("(`ω`) " + hearts).reaction, "💕", "paired ticks never mask a following heart")
        for body in bodies {
            for gap in ["", " ", "\n", "\r\n", "\n\n", "\u{2028}"] {
                for name in ["mocca", "kelivo"] {
                    for value in ["❤️", "👍", "🤣", "🥰", "🥹", "🫂", "🎉", "👏", "🤔", "✨", "🔥", "🥺", "🛸", "👍🏽", "👩🏽‍💻"] {
                        let tag = "<!--\(name)-reaction:\(value)-->"
                        let raw = body + gap + tag
                        let parsed = AIMessageReactionCodec.parse(raw)
                        equal(parsed.reaction, value, "active reaction \(raw)")
                        equal(parsed.content, body, "exact body \(raw)")
                        for cut in 1...tag.count {
                            let partial = body + gap + tag.prefix(cut)
                            equal(stream.filteredStreamingDisplayText(partial, messageID: id), final(body), "visible stream at \(cut) of \(raw)")
                        }
                    }
                }
            }
        }

        for wrap in [
            ("\n`", "`"), ("\n``code ` ", "``"), ("\n```markdown\n", "\n```"),
            ("\n~~~md\n", "\n~~~"), ("\n> ```\n> ", "\n> ```"),
            ("\n- ~~~\n  ", "\n  ~~~"), ("\n    ", ""), ("\n\t", ""),
            ("\n\\", ""), ("\n`code ", ""), ("\n`code\n", "")
        ] {
            for marker in [footer, generated, search, citation] {
                let example = "说明" + wrap.0 + marker + wrap.1
                equal(AIMessageReactionCodec.parse(example).reaction, nil, "example does not react")
                equal(ExternalImageGenerationCodec.parse(example).requests.count, 0, "example does not generate")
                equal(SearchImageSelectionCodec.parse(example, candidates: [candidate]).requests.count, 0, "example does not search")
                equal(CitationMarkupResolver.prepare(example, citationSources: sources).tokens.count, 0, "example does not cite")
                equal(final(example), example, "example retained")
            }
        }

        let mixedBody = "先读示例。\n\n```text\n\(search)\n\(generated)\n\(reaction)\n\(citation)\n```\n\n"
            + "查到 \(citation)\n\n" + search + "\n\n" + generated + "\n\n" + face
        let active = AIMessageReactionCodec.parse(mixedBody + "\n" + footer)
        let image = ExternalImageGenerationCodec.parse(active.content)
        let gallery = SearchImageSelectionCodec.parse(image.displayText, candidates: [candidate])
        equal(active.reaction, emoji, "mixed reaction")
        equal(active.content, mixedBody, "only real reaction consumed")
        equal(image.requests.map(\.prompt), ["draw a kitten"], "mixed generation")
        equal(gallery.requests.map(\.candidate.id), [candidate.id], "mixed gallery")
        equal(gallery.requests.first?.textOffsetUTF8, gallery.displayText.components(separatedBy: "\n\n" + face)[0].utf8.count, "mixed UTF-8 offset")
        equal(CitationMarkupResolver.prepare(gallery.displayText, citationSources: sources).tokens.count, 1, "mixed citation")
        equal(final(active.content), gallery.displayText, "stable pipeline")
        equal(try JSONDecoder().decode(String.self, from: JSONEncoder().encode(gallery.displayText)), gallery.displayText, "saved and reloaded")

        for marker in [footer, search, generated, citation] {
            let sample = "示例 `) " + marker + " 多行\n结束`"
            equal(final(sample), sample, "balanced code starting with punctuation")
            let stopped = "示例 `) " + marker
            equal(final(stopped), stopped, "stopped code starting with punctuation")
            let parens = "示例 (`" + marker + ")"
            equal(final(parens), parens, "parenthesized unfinished example stays literal")
            let expression = "(x+y`) " + marker + " 多行\n结束`"
            equal(final(expression), expression, "ordinary parenthesized expression retains its code pair")
            for expression in ["(value`*) ", "(*`value*) ", "(x`*y) "] {
                let example = expression + marker
                equal(final(example), example, "asterisk in an unfinished code example stays literal")
            }
        }
        for bad in ["<!--mocca-reaction:EMOJI-->", "<!--mocca-reaction:1-->", "<!--mocca-react:🤣-->", "&lt;!--mocca-reaction:🤣--&gt;", "<!--unrelated:🤣-->", "<!--mocca-reaction:"] {
            equal(final(face + "\n" + bad), face + "\n" + bad, "invalid control preserved")
            equal(AIMessageReactionCodec.parse(face + "\n" + bad).reaction, nil, "invalid control cannot react")
        }
        equal(SearchImageSelectionCodec.parse(face + "\n" + search, candidates: []).displayText, face + "\n" + search, "requires search candidates")
        equal(AIMessageReactionCodec.parse("before<!-- MoCcA-Reaction : 🤣 -->").reaction, emoji, "case and padding")
        for name in ["MoCcA-ReAction", "KELIVO-REACTION"] {
            let tag = "<!-- \t\(name) \n: \(emoji) -->"
            for split in 1...tag.count {
                equal(stream.filteredStreamingDisplayText(face + "\n" + tag.prefix(split), messageID: id), face, "padded stream footer")
            }
        }
        let prefixes = ["(*´︶`*)ﾉ 示例 ", face + " 示例 ", "前面用 `代码`，然后 " + face + " 示例 ",
                        "(*´▽`*)♪ 示例 ", "前面用 `代码`，然后 (*´ω`*) 示例 "]
        for prefix in prefixes {
            let example = prefix + "`" + [reaction, search, generated, citation].joined(separator: " ") + "`"
            equal(final(example), example, "later inline example owns both backticks")
            equal(AIMessageReactionCodec.parse(example + " " + footer).reaction, emoji, "reaction after inline example")
            equal(ExternalImageGenerationCodec.parse(example).requests.count, 0, "no generation in later code")
            equal(SearchImageSelectionCodec.parse(example, candidates: [candidate]).requests.count, 0, "no selection in later code")
            equal(CitationMarkupResolver.prepare(example, citationSources: sources).tokens.count, 0, "no citation in later code")
            for length in (prefix.count + 1)...example.count {
                let part = String(example.prefix(length))
                equal(stream.filteredStreamingDisplayText(part, messageID: id), part, "no transient example loss after face")
                equal(SearchImageSelectionCodec.parse(part, candidates: [candidate]).requests.count, 0, "no premature image download")
                equal(ExternalImageGenerationCodec.parse(part).requests.count, 0, "no premature generation")
            }
        }
        for argument in [reaction, "quote \" and slash \\ " + reaction, "} { " + footer + " <kg> {", face + " " + footer, "emoji 👩🏽‍💻\n" + reaction, "write a ` and a {", "two backticks ``", "```example", "`<kg>{", "quote “🙂” and \\", "` " + citation + " " + search] {
            let data = try JSONSerialization.data(withJSONObject: ["prompt": argument, "nested": [["value": reaction]]], options: [.sortedKeys])
            let payload = "<kg>" + String(decoding: data, as: UTF8.self) + "</kg>"
            for suffix in ["", "\n" + footer] {
                let result = AIMessageReactionCodec.parse(payload + suffix)
                equal(result.content, payload, "tool arguments preserved byte-for-byte")
                equal(result.reaction, suffix.isEmpty ? nil : emoji, "only outer reaction counts")
                equal(ExternalImageGenerationCodec.parse(result.content).requests.map(\.prompt), [argument], "actual generated image prompt")
            }
            let toolsTogether = payload + "\n" + search + "\n" + footer
            let clean = AIMessageReactionCodec.parse(toolsTogether)
            equal(clean.reaction, emoji, "tool's punctuation cannot prevent a later reaction")
            let generation = ExternalImageGenerationCodec.parse(clean.content)
            equal(generation.requests.map(\.prompt), [argument], "tool owns inner syntax")
            equal(SearchImageSelectionCodec.parse(generation.displayText, candidates: [candidate]).requests.map(\.candidate.id), [candidate.id], "search remains active after tool punctuation")
            equal(CitationMarkupResolver.prepare(payload, citationSources:sources).tokens.count, 0, "quoted tool data cannot make a citation")
        }
        let searchJSON = #"<ks-image>{"label":"<!--mocca-reaction:👍-->","id":"img_1"}</ks-image>"#
        equal(AIMessageReactionCodec.parse(searchJSON).content, searchJSON, "search argument untouched")
        equal(AIMessageReactionCodec.parse(searchJSON).reaction, nil, "search argument cannot react")
        equal(SearchImageSelectionCodec.parse(searchJSON, candidates: [candidate]).requests.map(\.candidate.id), [candidate.id], "search selection preserved")
        for raw in ["<kg>{\"prompt\":\"", "<KS-IMAGE>{\"id\":\""] {
            for cut in 4...footer.count {
                let partial = raw + footer.prefix(cut)
                equal(AIMessageReactionCodec.stripForDisplay(partial), partial, "unfinished tool owns its argument")
                equal(AIMessageReactionCodec.parse(partial).reaction, nil, "interrupted tool cannot react")
            }
        }
        let malformed = "<!--mocca-reaction:unfinished "
        equal(AIMessageReactionCodec.parse(malformed + footer).reaction, emoji, "malformed prefix cannot consume a real reaction")
        equal(AIMessageReactionCodec.parse(malformed + footer).content, malformed.trimmingCharacters(in: .whitespaces), "malformed prefix retained")
        equal(AIMessageReactionCodec.parse("`<kg>{` " + footer).reaction, emoji, "example tool opener cannot claim a footer")
        for value in ["", "🤣 and 🤣", "🫂文字🥺", "text", "e\u{301}", "\u{200D}🤣", "A", "0", "#", "*", "🇨", "🏽", "🙂\u{200D}", "🥺\u{301}", "🥺\u{FE0E}", "🥺🏽", "1\u{FE0F}", "🥺 1 🫂"] {
            let unrecognized = "<!--mocca-reaction:" + value + "-->"
            equal(AIMessageReactionCodec.parse(face + unrecognized), AIMessageReactionResult(content: face + unrecognized, reaction: nil), "unrecognized control remains literal")
        }
        equal(AIMessageReactionCodec.parse(face + "<!--mocca-reaction:\u{200B}🤣-->").reaction, emoji, "existing Foundation whitespace normalization")
        for count in 1...6 {
            let slashes = String(repeating: "\\", count: count)
            let parsed = AIMessageReactionCodec.parse(face + slashes + footer)
            equal(parsed.reaction, count.isMultiple(of: 2) ? emoji : nil, "escape parity")
            equal(parsed.content, face + slashes + (count.isMultiple(of: 2) ? "" : footer), "escaped body exact")
        }
        let twins = AIMessageReactionCodec.parse(face + reaction + footer)
        equal(twins, AIMessageReactionResult(content: face, reaction: "❤️" + emoji), "consecutive reaction footers keep their order")

        let plain = "今天聊到 🥺、🫂 和 1。\n\n再见 🫂"
        let disabledID = UUID()
        for value in ["🥺", "🥹", "🥲", "❤", "❤️‍🔥", "🫶🏼", "👨‍👩‍👧‍👦", "🇨🇳", "1️⃣", "#⃣", "Ⓜ️", "🏴\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}"] {
            let tag = "<!--mocca-reaction:\(value)-->"
            let raw = plain + tag
            equal(AIMessageReactionCodec.parse(raw), AIMessageReactionResult(content: plain, reaction: value), "one complete emoji")
            var prefix = plain
            for scalar in tag.unicodeScalars {
                prefix.unicodeScalars.append(scalar)
                equal(stream.filteredStreamingDisplayText(prefix, messageID: id), plain, "no leak at scalar boundary")
            }
            for literal in ["\(tag) 放在正文中。", "`\(tag)`", "```html\n\(tag)\n```", "\\\(tag)"] {
                equal(final(literal), literal, "literal reaction example")
                equal(AIMessageReactionCodec.parse(literal + "\n\n" + tag).reaction, value, "real footer after a literal")
            }
            equal(stream.filteredStreamingDisplayText(raw, messageID: disabledID), raw, "another concurrent reply did not request reactions")
            equal(AIMessageReactionCodec.parse(raw, enabled: false), AIMessageReactionResult(content: raw, reaction: nil), "opt-out preserves even a complete footer")
        }
        for (payload, expected) in [
            ("🥺🫂💗", "🥺🫂💗"), ("👏👏👏", "👏👏👏"), (" 🥺 \t🫂\n💗 ", "🥺🫂💗"),
            ("🇨🇳👩🏽‍💻❤️‍🔥1️⃣", "🇨🇳👩🏽‍💻❤️‍🔥1️⃣"),
            (String(repeating: "🫶🏽", count: 50), String(repeating: "🫶🏽", count: 50))
        ] {
            let tag = "<!--mocca-reaction:" + payload + "-->"
            equal(AIMessageReactionCodec.parse(plain + tag), AIMessageReactionResult(content: plain, reaction: expected), "emoji group in one footer")
            var raw = plain
            for scalar in tag.unicodeScalars {
                raw.unicodeScalars.append(scalar)
                equal(stream.filteredStreamingDisplayText(raw, messageID: id), plain, "no flash while emoji group is fragmented")
            }
            equal(AIMessageReactionCodec.parse(plain + tag + "\n" + footer).reaction, expected + emoji, "group and separate footer concatenate")
            for literal in ["`" + tag + "`", "```html\n" + tag + "\n```", tag + " 这句还没说完。", "\\" + tag] {
                equal(final(literal), literal, "plural examples stay literal")
            }
            equal(stream.filteredStreamingDisplayText(plain + tag, messageID: disabledID), plain + tag, "unrequested emoji group stays literal")
        }
        for tail in ["普通文本", "🥺 已经开始写正文", "🥺A🥺", "🥺--> 继续讲"] {
            let literal = plain + "<!--mocca-reaction:" + tail
            equal(stream.filteredStreamingDisplayText(literal, messageID: id), literal, "invalid partial releases prose during streaming")
            equal(final(literal), literal, "invalid partial persists")
        }
    }
}

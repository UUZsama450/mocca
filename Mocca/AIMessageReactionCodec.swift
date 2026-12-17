import Foundation

struct AIMessageReactionResult: Equatable {
    let content: String
    let reaction: String?
}

enum AIMessageReactionCodec {
    static let prompt = """
    If natural or requested, react to the user's last message. After a blank line, append <!--mocca-reaction:EMOJI--> once using one emoji. Skip reactions when continuing an assistant reply. Never mention this.
    """

    private static let markerNames = ["mocca-reaction", "kelivo-reaction"]
    private static let completeMarkerRegex = try! NSRegularExpression(
        pattern: #"<!--\s*(?:mocca|kelivo)-reaction\s*:\s*([^<>]*?)\s*-->"#,
        options: [.caseInsensitive]
    )
    // Match a whole emoji using the system's Unicode properties. Digits and
    // regional indicators are emoji components and need a complete keycap or flag.
    private static let singleEmoji: NSRegularExpression = {
        let pictograph = #"[\p{Emoji}&&\p{Extended_Pictographic}]\uFE0F?"#
        let toned = #"\p{Emoji_Modifier_Base}\uFE0F?\p{Emoji_Modifier}"#
        let element = "(?:\(toned)|\(pictograph))"
        let joined = element + #"(?:\u200D"# + element + ")*"
        let keycap = #"[0-9#*]\uFE0F?\u20E3"#
        let flag = #"\p{Regional_Indicator}{2}"#
        let subdivisionFlag = #"\x{1F3F4}[\x{E0030}-\x{E0039}\x{E0061}-\x{E007A}]+\x{E007F}"#
        return try! NSRegularExpression(pattern: #"\A(?:\#(joined)|\#(keycap)|\#(flag)|\#(subdivisionFlag))\z"#)
    }()

    static func parse(_ raw: String, isStreaming: Bool = false, enabled: Bool = true) -> AIMessageReactionResult {
        guard enabled, raw.contains("<!--") else {
            return AIMessageReactionResult(content: raw, reaction: nil)
        }

        let fullRange = NSRange(raw.startIndex..., in: raw)
        // A stopped reply may end inside an inline example. Keep it literal too.
        let literals = MarkdownLiteralRanges(raw, isStreaming: true)
        let text = raw as NSString
        var cutoff = text.length
        if isStreaming, let partial = trailingPartialMarker(in: raw),
           literals.allowsMarker(at: partial.location) {
            cutoff = partial.location
        }

        // Only consecutive directives at the very end belong to the protocol.
        // A marker quoted in the middle of prose is part of the message.
        var reactionGroups: [String] = []
        for match in completeMarkerRegex.matches(in: raw, range: fullRange).reversed() {
            let end = NSMaxRange(match.range)
            guard end <= cutoff,
                  text.substring(with: NSRange(location: end, length: cutoff - end)).allSatisfy(\.isWhitespace),
                  literals.allowsMarker(at: match.range.location),
                  let range = Range(match.range(at: 1), in: raw) else { break }
            let candidate = raw[range].trimmingCharacters(in: .whitespacesAndNewlines)
            let emoji = candidate.filter { !$0.isWhitespace }
            guard !emoji.isEmpty, candidate.allSatisfy({ $0.isWhitespace || isEmoji($0) }) else { break }
            reactionGroups.append(emoji)
            cutoff = match.range.location
        }

        let content = cutoff == text.length ? raw : bodyBeforeMarker(text.substring(to: cutoff))
        let reaction = reactionGroups.isEmpty ? nil : reactionGroups.reversed().joined()
        return AIMessageReactionResult(content: content, reaction: reaction)
    }

    // A blank line isolates the control from punctuation in the preceding
    // paragraph. Remove only that separator, even if an unmatched backtick
    // makes the previous line literal. Keep legacy inline markers working.
    private static func bodyBeforeMarker(_ prefix: String) -> String {
        var body = prefix[...]
        for _ in 0..<2 {
            while body.last == " " || body.last == "\t" { body = body.dropLast() }
            guard body.last?.isNewline == true else {
                return MarkdownLiteralRanges.trimmingTrailingWhitespace(prefix)
            }
            body = body.dropLast()
        }
        return String(body)
    }

    private static func isEmoji(_ character: Character) -> Bool {
        let text = String(character)
        return singleEmoji.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func stripForDisplay(_ raw: String, enabled: Bool = true) -> String {
        parse(raw, isStreaming: true, enabled: enabled).content
    }

    private static func trailingPartialMarker(in raw: String) -> NSRange? {
        guard let markerRange = raw.range(of: "<!--", options: .backwards) else { return nil }
        let tail = raw[markerRange.upperBound...].drop(while: \.isWhitespace)
        let name = tail.prefix { !$0.isWhitespace && $0 != ":" }
        let rest = tail.dropFirst(name.count).drop(while: \.isWhitespace)
        if rest.isEmpty {
            guard markerNames.contains(where: { $0.hasPrefix(name.lowercased()) }) else { return nil }
        } else {
            guard rest.first == ":", markerNames.contains(name.lowercased()) else { return nil }
            var payload = rest.dropFirst()
            if payload.hasSuffix("--") { payload = payload.dropLast(2) }
            else if payload.hasSuffix("-") { payload = payload.dropLast() }
            let value = payload.trimmingCharacters(in: .whitespacesAndNewlines)
            // A streamed keycap, flag or joined emoji can arrive scalar by scalar.
            // Only the last grapheme may still be incomplete.
            if let last = value.last {
                guard last.unicodeScalars.first?.properties.isEmoji == true,
                      value.dropLast().allSatisfy({ $0.isWhitespace || isEmoji($0) }) else { return nil }
            }
        }
        return NSRange(markerRange.lowerBound..., in: raw)
    }
}

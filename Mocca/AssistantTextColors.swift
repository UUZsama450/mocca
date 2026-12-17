import SwiftUI
import UIKit

extension ChatMessage {
    /// Keep editable Markdown in storage. Do not read out style instructions or
    /// teach future replies to repeat them after the preference is switched off.
    var textForReading: String {
        role == .assistant ? AssistantTextColors.plain(text) : text
    }
}

/// Only assistant prose opts in. No HTML, URL scheme or arbitrary color values.
struct AssistantTextColors: Hashable {
    let enabled: Bool
    let streaming: Bool
    var paletteStyle: UIUserInterfaceStyle = .unspecified

    /// Estimated sRGB fill for a custom bubble over the light/dark system canvas.
    /// Both palettes are bounded. On a midtone keep the user's original ink.
    func onBubble(_ argb: Int, opacity: Double, dark: Bool) -> Self {
        let alpha = Double(argb >> 24 & 255) / 255 * opacity
        func linear(_ shift: Int) -> Double {
            let channel = Double(argb >> shift & 255) / 255 * alpha + (dark ? 0 : 1 - alpha)
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        let luminance = 0.2126 * linear(16) + 0.7152 * linear(8) + 0.0722 * linear(0)
        // Minimum 4.5:1 for every accent against the estimated solid fill.
        guard luminance <= 0.056 || luminance >= 0.77 else {
            return Self(enabled: false, streaming: streaming)
        }
        return Self(enabled: enabled, streaming: streaming, paletteStyle: luminance < 0.5 ? .dark : .light)
    }

    static let prompt = """
    Optionally color short phrases like {{color:pink:hello}} or # {{color:red:Title}} in the reply's language. Use pink, red, orange, green, teal, blue or purple. Don't nest or use in links, math, code or structured output.
    """

    private static func tint(_ light: Int, _ dark: Int) -> UIColor {
        UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }

    private static let palette = [
        "pink": tint(0xB62366, 0xFF91C4), "red": tint(0xBA2935, 0xFF908B),
        "orange": tint(0xA54B03, 0xFFB675), "green": tint(0x167143, 0x74DCA3),
        "teal": tint(0x007075, 0x66DADF), "blue": tint(0x185AC2, 0x8DBDFF),
        "purple": tint(0x7841BB, 0xC5A5FF)
    ]
    private static let openings = palette.keys.map { "{{color:\($0):" }
    // Do not rewrite the target of a Markdown link or an unescaped URL.
    private static let span = try! NSRegularExpression(
        pattern: #"\]\([^\s)]*\)|(?i:https?://|mailto:)[^\s<>)]*|\{\{color:([a-z]{3,6}):([^{}\r\n|]{0,128})(\}\}|\}?\z)"#
    )

    static func plain(_ source: String) -> String {
        guard source.utf8.contains(123), source.contains("{{color:") else { return source }
        return AssistantTextColors(enabled: false, streaming: false).prepare(source, forReading: true).text
    }

    // Both edges are temporary, so Markdown sees one paragraph and can keep
    // emphasis across a color change. Never count offsets in the source after
    // Markdown has removed its own punctuation.
    private static let edge: Character = "\u{E04C}"

    private func prepare(_ source: String, forReading: Bool) -> (text: String, colors: [UIColor]) {
        let original = (source, [UIColor]())
        guard source.utf8.contains(123) else { return original }
        let tail = streaming ? source.suffix(16).lastIndex(of: "{") : nil
        var end = source.endIndex
        if let tail {
            let start = tail > source.startIndex && source[source.index(before: tail)] == "{"
                ? source.index(before: tail) : tail
            let fragment = source[start...]
            if Self.openings.contains(where: { $0.hasPrefix(fragment) && $0.count > fragment.count }) {
                end = start
            }
        }
        guard end != source.endIndex || source.contains("{{color:") else { return original }
        let literals = MarkdownLiteralRanges(source, isStreaming: streaming)
        // When rendering, math has already been replaced by opaque tokens.
        let math = forReading ? MarkdownMathSyntax.prepare(source).tokens : []
        var token = 0
        func allowed(_ offset: Int) -> Bool {
            while token < math.count, NSMaxRange(math[token].range) <= offset { token += 1 }
            return (token == math.count || offset < math[token].range.location) && literals.allowsMarker(at: offset)
        }
        let mark = enabled && !source.contains(Self.edge)
        var result = "", colors: [UIColor] = []
        var cursor = source.startIndex
        Self.span.enumerateMatches(in: source, range: NSRange(source.startIndex..., in: source)) { match, _, _ in
            guard let match, match.range(at: 1).location != NSNotFound,
                  let range = Range(match.range, in: source), range.upperBound <= end,
                  let name = Range(match.range(at: 1), in: source),
                  let color = Self.palette[String(source[name])],
                  let body = Range(match.range(at: 2), in: source),
                  allowed(match.range.location), allowed(match.range(at: 3).location) else { return }
            let closed = match.range(at: 3).length == 2
            guard !body.isEmpty || streaming && !closed else { return }
            result += source[cursor..<range.lowerBound]
            let highlight = mark && (closed || streaming)
            if highlight { result.append(Self.edge); colors.append(color) }
            result += source[body]
            if highlight { result.append(Self.edge) }
            cursor = range.upperBound
        }
        if end != source.endIndex && !allowed(end.utf16Offset(in: source)) { end = source.endIndex }
        guard cursor != source.startIndex || end != source.endIndex else { return original }
        result += source[cursor..<end]
        return (result, colors)
    }

    func rendered(_ source: String, parse: (String) -> AttributedString) -> AttributedString {
        let prepared = prepare(source, forReading: false)
        let parsed = parse(prepared.text)
        guard !prepared.colors.isEmpty else { return parsed }
        let edges = parsed.characters.indices.filter { parsed.characters[$0] == Self.edge }
        guard edges.count == prepared.colors.count * 2 else {
            // An entity or Markdown destination consumed or produced a marker.
            return parse(Self.plain(source))
        }
        var output = AttributedString()
        var start = parsed.startIndex
        for (index, color) in prepared.colors.enumerated() {
            let left = edges[2 * index], right = edges[2 * index + 1]
            output.append(AttributedString(parsed[start..<left]))
            var phrase = AttributedString(parsed[parsed.characters.index(after: left)..<right])
            let ink = paletteStyle == .unspecified ? color
                : color.resolvedColor(with: UITraitCollection(userInterfaceStyle: paletteStyle))
            for run in phrase.runs where run.link == nil && run.inlinePresentationIntent?.contains(.code) != true {
                phrase[run.range].uiKit.foregroundColor = ink
            }
            output.append(phrase)
            start = parsed.characters.index(after: right)
        }
        output.append(AttributedString(parsed[start...]))
        return output
    }
}

import Foundation

/// Delimiter recognition only. It never evaluates TeX or changes stored messages.
enum MarkdownMathSyntax {
    struct Token {
        let marker: String
        let range: NSRange
        let source: String
        let latex: String
        let display: Bool
        let isClosed: Bool
    }
    struct Prepared {
        let markdown: String
        let tokens: [Token]
    }

    static func mayContainMath(_ source: String) -> Bool {
        source.utf8.contains(36) || (source.utf8.contains(92) && (source.contains(#"\("#) || source.contains(#"\["#)))
    }

    static func containsClosedMath(_ source: String) -> Bool {
        mayContainMath(source) && prepare(source).tokens.contains(where: \.isClosed)
    }

    static func prepare(_ source: String) -> Prepared {
        guard mayContainMath(source) else { return Prepared(markdown: source, tokens: []) }
        let units = Array(source.utf16)
        let original = source as NSString
        var prefix = "\u{F0000}math"
        while source.contains(prefix) { prefix += "m" }
        var tokens: [Token] = []
        var output = ""
        var copiedThrough = 0
        scan(MarkdownKaomoji.maskingAccents(in: source, units: units), codeSpanHasBlankLine: { hasBlankLine(in: original, range: NSRange($0)) }) { span in
            let start = span.range.lowerBound
            let end = span.range.upperBound
            let marker = prefix + String(tokens.count) + "\u{F0001}"
            output += original.substring(with: NSRange(location: copiedThrough, length: start - copiedThrough))
            tokens.append(Token(marker: marker, range: NSRange(span.range),
                                source: original.substring(with: NSRange(span.range)),
                                latex: original.substring(with: NSRange(span.content)),
                                display: span.display, isClosed: span.isClosed))
            if span.display, span.isClosed, start > 0, units[start - 1] != 10 { output += "\n" }
            output += marker
            if span.display, span.isClosed, end < units.count, units[end] != 10 { output += "\n" }
            copiedThrough = end
        }
        guard !tokens.isEmpty else { return Prepared(markdown: source, tokens: []) }
        output += original.substring(from: copiedThrough)
        return Prepared(markdown: output, tokens: tokens)
    }

    struct Span {
        let range: Range<Int>
        let content: Range<Int>
        let display: Bool
        let isClosed: Bool
    }

    /// Markdown source positions use UTF-8 offsets; native text attachments use UTF-16.
    /// Both call the same scanner, since all TeX delimiters are ASCII.
    // Keep cmark's byte positions aligned with the source. In tables we
    // must skip pipes inside closed math or inline code, never the entire row.
    static func blockMask(in source: String, bytes: [UInt8],
                          possiblePriceBreak: (Int, Bool) -> Void = { _, _ in }) -> [UInt8]? {
        let mayHaveMath = bytes.contains(36) || (bytes.contains(92) && (bytes.contains(40) || bytes.contains(91)))
        guard mayHaveMath || (bytes.contains(96) && bytes.contains(124)) else { return nil }
        var masked = bytes
        var changed = false
        let utf8 = source.utf8
        // An unfinished display delimiter in literal code must not hide
        // subsequent blocks. Consult the existing literal guard only for
        // display openers, before consuming the rest of the input.
        lazy var couldContainCode = bytes.contains(9) || source.contains("    ")
            || source.contains("```") || source.contains("~~~")
        var literals: MarkdownLiteralRanges?
        scan(MarkdownKaomoji.maskingAccents(in: source, units: bytes), maskingBlocks: true, displayInCode: { index in
            guard couldContainCode else { return false }
            if literals == nil { literals = MarkdownLiteralRanges(source) }
            let offset = utf8.index(utf8.startIndex, offsetBy: index)
            return literals?.contains(offset.utf16Offset(in: source)) == true
        }, codeSpanHasBlankLine: { range in
            let lower = utf8.index(utf8.startIndex, offsetBy: range.lowerBound)
            let upper = utf8.index(utf8.startIndex, offsetBy: range.upperBound)
            return hasBlankLine(in: source as NSString, range: NSRange(lower..<upper, in: source))
        }, inlineCode: { range in
            guard !bytes[range].contains(10), !bytes[range].contains(13) else { return }
            for i in range where bytes[i] == 124 { masked[i] = 120; changed = true }
        }) { span in
            // A dollar before a price can pair with the currency suffix in a
            // later cell. Report only plausible separators. The table knows
            // whether the row actually needs another column.
            if span.isClosed, span.content.lowerBound == span.range.lowerBound + 1,
               let last = bytes[span.content].last, (48...57).contains(last),
               let pipe = bytes[span.content].firstIndex(of: 124),
               isAmount(bytes[span.content.lowerBound..<pipe]) {
                let suffix = bytes[(pipe + 1)..<span.content.upperBound].drop(while: isSpace)
                let numericOnly = isAmount(suffix)
                var escaped = false
                for i in pipe..<span.content.upperBound {
                    if escaped { escaped = false; continue }
                    if bytes[i] == 92 { escaped = true }
                    if bytes[i] == 124 { possiblePriceBreak(i, numericOnly) }
                }
            }
            for i in span.range where bytes[i] != 10 && bytes[i] != 13 {
                if !span.isClosed && bytes[i] == 124 { continue }
                masked[i] = 120
            }
            changed = true
        }
        return changed ? masked : nil
    }

    private static func isAmount<Unit: FixedWidthInteger & UnsignedInteger>(_ units: ArraySlice<Unit>) -> Bool {
        guard let first = units.first, (48...57).contains(first) else { return false }
        return units.allSatisfy { (48...57).contains($0) || $0 == 46 || $0 == 44 || $0 == 32 || $0 == 9 }
    }

    private static func scan<Unit: FixedWidthInteger & UnsignedInteger>(
        _ units: [Unit], maskingBlocks: Bool = false, displayInCode: (Int) -> Bool = { _ in false },
        codeSpanHasBlankLine: (Range<Int>) -> Bool, inlineCode: (Range<Int>) -> Void = { _ in }, _ visit: (Span) -> Void
    ) {
        var index = 0
        // Index backtick runs once. Unmatched runs must not repeatedly scan the suffix.
        var runLengths: [Int: Int] = [:]
        var nextRun: [Int: Int] = [:]
        var closerByWidth: [Int: Int] = [:]
        var scan = units.count
        while scan > 0 {
            guard units[scan - 1] == 96 else { scan -= 1; continue }
            let end = scan
            while scan > 0, units[scan - 1] == 96 { scan -= 1 }
            var prefix = scan
            while prefix > 0, units[prefix - 1] == 92 { prefix -= 1 }
            // Outside code, an odd backslash escapes the first tick only. Inside
            // code, the full run can close a span regardless of backslashes.
            let opener = scan + (scan - prefix) % 2
            if opener < end {
                let width = end - opener
                runLengths[opener] = width
                nextRun[opener] = closerByWidth[width]
            }
            closerByWidth[end - scan] = scan
            scan = prefix
        }
        while index < units.count {
            if (units[index] == 96 || units[index] == 126), let end = fenceEnd(at: index, in: units) {
                index = end
                continue
            }
            if units[index] == 96, let length = runLengths[index] {
                if let close = nextRun[index] {
                    if length >= 3 || !units[index..<close].contains(10) || !codeSpanHasBlankLine(index..<close) {
                        inlineCode(index..<(close + length))
                        index = close + length
                        continue
                    }
                }
                index += length
                continue
            }
            // Link destinations / autolinks are URL data, not formula prose.
            if units[index] == 93, index + 1 < units.count, units[index + 1] == 40 {
                index += 2
                var depth = 1
                while index < units.count, depth > 0 {
                    if units[index] == 92 { index += 2; continue }
                    if units[index] == 40 { depth += 1 }
                    if units[index] == 41 { depth -= 1 }
                    index += 1
                }
                continue
            }
            if units[index] == 60 {
                if let close = units[index...].firstIndex(of: 62) { index = close + 1; continue }
            }
            var width = 0
            var display = false
            var closeFirst: Unit = 0
            var closeSecond: Unit?
            if units[index] == 36 {
                display = index + 1 < units.count && units[index + 1] == 36
                width = display ? 2 : 1
                closeFirst = 36
                closeSecond = display ? 36 : nil
                // An opening dollar cannot be followed by whitespace.
                if !display, index + 1 == units.count || isSpace(units[index + 1]) {
                    index += width; continue
                }
            } else if units[index] == 92, index + 1 < units.count,
                      units[index + 1] == 40 || units[index + 1] == 91 {
                width = 2
                display = units[index + 1] == 91
                closeFirst = 92
                closeSecond = display ? 93 : 41
            } else {
                index += units[index] == 92 ? 2 : 1
                continue
            }
            if display && displayInCode(index) {
                index += width
                continue
            }
            let bodyStart = index + width
            var end = bodyStart
            var close: Int?
            // Consume one delimiter span at a time. Size limits belong to the
            // typesetter, so an oversized formula still falls back intact.
            let limit = units.count
            while end < limit {
                if !display, units[end] == 10 || units[end] == 13 || units[end] == 96 { break }
                if units[end] == closeFirst,
                   closeSecond == nil || (end + 1 < limit && units[end + 1] == closeSecond) {
                    let after = end + width
                    let validDollar = width != 1 || (end > bodyStart && !isSpace(units[end - 1])
                        && (after == units.count || !(48...57).contains(units[after]) && units[after] != 36))
                    // In a compact row such as $5|$|x|$, the next dollar
                    // opens the absolute value. Leave it for the next scan.
                    if maskingBlocks, width == 1, end > bodyStart, units[end - 1] == 124,
                       isAmount(units[bodyStart..<(end - 1)]) { break }
                    if validDollar { close = end; break }
                    if width == 1 { break }
                }
                end += units[end] == 92 ? 2 : 1
            }
            if close == nil, width == 1 { index += 1; continue }
            // Unclosed explicit math stays literal; no speculative typesetting.
            let consumed = close.map { $0 + width } ?? min(end, units.count)
            guard consumed >= index + width else { index += width; continue }
            visit(Span(range: index..<consumed, content: bodyStart..<(close ?? consumed),
                       display: display, isClosed: close != nil))
            index = consumed
        }
    }

    private static func hasBlankLine(in original: NSString, range: NSRange) -> Bool {
        original.substring(with: range).range(of: #"\r?\n[ \t]*\r?\n"#, options: .regularExpression) != nil
    }

    private static func fenceEnd<Unit: FixedWidthInteger & UnsignedInteger>(
        at index: Int, in units: [Unit]
    ) -> Int? {
        var prefix = index
        while prefix > 0, units[prefix - 1] == 32 || units[prefix - 1] == 9 { prefix -= 1 }
        guard prefix == 0 || units[prefix - 1] == 10 else { return nil }
        let marker = units[index]
        var start = index
        while start < units.count, units[start] == marker { start += 1 }
        let length = start - index
        guard length >= 3 else { return nil }
        var cursor = start
        while cursor < units.count {
            if units[cursor] == 10 {
                var end = cursor + 1
                while end < units.count, units[end] == 32 || units[end] == 9 { end += 1 }
                let runStart = end
                while end < units.count, units[end] == marker { end += 1 }
                if end - runStart >= length {
                    var tail = end
                    while tail < units.count, units[tail] == 32 || units[tail] == 9 || units[tail] == 13 { tail += 1 }
                    if tail == units.count || units[tail] == 10 { return tail }
                }
            }
            cursor += 1
        }
        return units.count
    }

    private static func isSpace<Unit: FixedWidthInteger & UnsignedInteger>(_ unit: Unit) -> Bool {
        unit == 32 || unit == 9 || unit == 10 || unit == 13
    }
}

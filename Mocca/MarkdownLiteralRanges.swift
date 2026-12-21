import Foundation

/// A bounded, closed face can contain Markdown punctuation. Keep offsets in the
/// caller's original string; never rewrite chat storage, code or tool arguments.
enum MarkdownKaomoji {
    private static let mouths = Set("ω▽∀Дд益ㅅᴥᗜヮ∇ᵕڡ◡ツ_")
    private static let features = Set("´｀`'‘’^＾・･·•｡。；;:°ﾟ˘￣¬≧≦><＞＜つっ╥ＴTＱQoＯ-＿~～ ́̀\\*๑ˊˋ✧☉≖≡◕≪≫•́•̀")

    static func isFace(_ inside: ArraySlice<Character>) -> Bool {
        guard (2...23).contains(inside.count) else { return false }
        // Recognize a single symbolic mouth between accent eyes by shape.
        // Some mouths (e.g. ︶) are Unicode bracket punctuation, not operators.
        let hasCheeks = inside.first == "*" && inside.last == "*"
        let face = hasCheeks ? inside.dropFirst().dropLast() : inside
        if face.count == 3, face.first == "´", face.last == "`" {
            let mouth = face[face.startIndex + 1]
            if !mouth.isASCII, mouth.isPunctuation || mouth.isSymbol { return true }
        }
        // A single emphasized variable such as （*ω*） is still Markdown.
        if inside.count == 3, let edge = inside.first, edge == inside.last,
           edge == "*" || edge == "_", inside[inside.startIndex + 1].isLetter { return false }
        var mouth = false
        var mark = false
        var previous: Character?
        for c in inside {
            if c == previous && (c == "`" || c == "*" || c == "_") { return false }
            if c == " " { continue }
            if mouths.contains(c) { mouth = true }
            else if !features.contains(c) { return false }
            if !c.isWhitespace && c != "`" && c != "_" { mark = true }
            previous = c
        }
        return mouth && mark
    }

    // The Japanese sweat gesture ends in `A rather than a closing parenthesis.
    // Keep the exception narrow: require an accented face ending in Д or ω.
    static func isSweatFace(_ cheek: ArraySlice<Character>) -> Bool {
        guard let last = cheek.last, last == "Д" || last == "ω",
              cheek.contains("´"), cheek.contains("；") || cheek.contains(";") else { return false }
        return isFace(cheek)
    }

    static func punctuation(in chars: [Character]) -> Set<Int> {
        var offsets = Set<Int>()
        for left in chars.indices where chars[left] == "(" || chars[left] == "（" {
            let closer: Character = chars[left] == "(" ? ")" : "）"
            let limit = min(chars.count, left + 25)
            var right = left + 1
            while right < limit, chars[right] != closer, chars[right] != "(",
                  chars[right] != "（", !chars[right].isNewline {
                if chars[right] == "`", right + 1 < limit, chars[right + 1] == "A",
                   isSweatFace(chars[(left + 1)..<right]) { offsets.insert(right); break }
                right += 1
            }
            guard right < limit, chars[right] == closer else { continue }
            let inner = chars[(left + 1)..<right]
            if isFace(inner) {
                for i in inner.indices where chars[i] == "`" || chars[i] == "_" || chars[i] == "*" {
                    offsets.insert(i)
                }
            }
            // Two common poses have their arms outside the parentheses.
            if left > 0, right + 1 < chars.count, chars[left - 1] == "_", chars[right + 1] == "_" {
                if inner.elementsEqual(":3」∠") {
                    offsets.insert(left - 1); offsets.insert(right + 1)
                } else if inner.elementsEqual("ツ"), left >= 3, right + 3 < chars.count,
                          chars[left - 3] == "¯", chars[left - 2] == "\\", chars[right + 2] == "/", chars[right + 3] == "¯" {
                    offsets.insert(left - 2); offsets.insert(left - 1); offsets.insert(right + 1)
                }
            }
        }
        return offsets
    }

    // Math delimiters use UTF-16 for attachments and UTF-8 for document ranges.
    static func maskingAccents<Unit: FixedWidthInteger & UnsignedInteger>(
        in source: String, units: [Unit]
    ) -> [Unit] {
        // Large fenced snippets often contain parentheses but no single
        // backticks. Avoid making a Character array for the entire message.
        guard let start = units.firstIndex(of: 96),
              units[start...].indices.contains(where: { i in
                  units[i] == 96 && (i == 0 || units[i - 1] != 96)
                    && (i + 1 == units.count || units[i + 1] != 96)
              }), source.contains("(") || source.contains("（") else { return units }
        let chars = Array(source)
        let positions = punctuation(in: chars)
        guard !positions.isEmpty else { return units }
        var result = units
        var offset = 0
        for (i, c) in chars.enumerated() {
            if c == "`", positions.contains(i) { result[offset] = 120 }
            offset += Unit.bitWidth == 8 ? c.utf8.count : c.utf16.count
        }
        return result
    }
}

/// Ranges which must stay literal before Markdown rendering. Control codecs use
/// UTF-16 offsets, just like NSRegularExpression; no replacement is made here.
struct MarkdownLiteralRanges {
    private struct Line {
        let start: Int
        let contentEnd: Int
        let end: Int
    }

    private let units: [UInt16]
    private let lines: [Line]
    private(set) var ranges: [NSRange] = []
    private var toolStrings = IndexSet()

    init(_ source: String, isStreaming: Bool = false) {
        units = Array(source.utf16)
        var rows: [Line] = []
        var start = 0
        while start < units.count {
            var end = start
            while end < units.count, !Self.isNewline(units[end]) { end += 1 }
            let contentEnd = end
            if end < units.count {
                end += 1
                if units[end - 1] == 13, end < units.count, units[end] == 10 { end += 1 }
            }
            rows.append(Line(start: start, contentEnd: contentEnd, end: end))
            start = end
        }
        lines = rows

        var blocks: [NSRange] = []
        var fence: (start: Int, marker: UInt16, width: Int, quoteDepth: Int)?
        var indentedStart: Int?
        var indentedEnd = 0
        for line in lines {
            let prefix = Self.contentStart(line, units: units)
            let cursor = prefix.index
            if let open = fence, prefix.quoteDepth < open.quoteDepth {
                blocks.append(NSRange(location: open.start, length: line.start - open.start))
                fence = nil
            }
            if let open = fence {
                var end = cursor
                while end < line.contentEnd, units[end] == open.marker { end += 1 }
                if end - cursor >= open.width,
                   units[end..<line.contentEnd].allSatisfy(Self.isHorizontalSpace) {
                    blocks.append(NSRange(location: open.start, length: line.end - open.start))
                    fence = nil
                }
                continue
            }
            let blank = units[line.start..<line.contentEnd].allSatisfy(Self.isHorizontalSpace)
            // Blank lines between indented code lines are part of the example.
            if prefix.indentation >= 4 || (indentedStart != nil && blank) {
                if indentedStart == nil { indentedStart = line.start }
                indentedEnd = line.end
                continue
            }
            if let begin = indentedStart {
                blocks.append(NSRange(location: begin, length: indentedEnd - begin))
                indentedStart = nil
            }
            if cursor < line.contentEnd, units[cursor] == 96 || units[cursor] == 126 {
                let marker = units[cursor]
                var end = cursor
                while end < line.contentEnd, units[end] == marker { end += 1 }
                if end - cursor >= 3,
                   marker != 96 || !units[end..<line.contentEnd].contains(96) {
                    fence = (line.start, marker, end - cursor, prefix.quoteDepth)
                    continue
                }
            }
        }
        if let open = fence {
            blocks.append(NSRange(location: open.start, length: units.count - open.start))
        }
        if let begin = indentedStart {
            blocks.append(NSRange(location: begin, length: indentedEnd - begin))
        }
        ranges = blocks

        // Inline code pairs equal-length backtick runs, and cannot cross a block
        // boundary. Index runs once instead of rescanning every unmatched suffix.
        var blockIndex = 0
        var segmentStart: Int?
        var segmentEnd = 0
        var arguments = ToolArguments(source)
        for line in lines {
            while blockIndex < blocks.count, NSMaxRange(blocks[blockIndex]) <= line.start { blockIndex += 1 }
            let blocked = blockIndex < blocks.count && blocks[blockIndex].location < line.end
            let blank = units[line.start..<line.contentEnd].allSatisfy(Self.isHorizontalSpace)
            if blocked || blank {
                if let begin = segmentStart { scanInline(begin..<segmentEnd, isStreaming: isStreaming, arguments: &arguments) }
                segmentStart = nil
            } else {
                if segmentStart == nil { segmentStart = line.start }
                segmentEnd = line.end
            }
        }
        if let begin = segmentStart { scanInline(begin..<segmentEnd, isStreaming: isStreaming, arguments: &arguments) }
        toolStrings = arguments.strings
        ranges.sort { $0.location < $1.location }
    }

    func contains(_ offset: Int) -> Bool {
        var low = 0
        var high = ranges.count
        while low < high {
            let middle = (low + high) / 2
            if NSMaxRange(ranges[middle]) <= offset { low = middle + 1 } else { high = middle }
        }
        return low < ranges.count && ranges[low].location <= offset
    }

    func allowsMarker(at offset: Int) -> Bool {
        !contains(offset) && !toolStrings.contains(offset) && !isEscaped(offset)
    }

    private func isEscaped(_ offset: Int) -> Bool {
        var cursor = offset
        while cursor > 0, units[cursor - 1] == 92 { cursor -= 1 }
        return (offset - cursor) % 2 == 1
    }

    private mutating func scanInline(_ segment: Range<Int>, isStreaming: Bool, arguments: inout ToolArguments) {
        var runs: [(start: Int, width: Int)] = []
        var cursor = segment.lowerBound
        while cursor < segment.upperBound {
            if units[cursor] != 96 { cursor += 1; continue }
            let start = cursor
            while cursor < segment.upperBound, units[cursor] == 96 { cursor += 1 }
            runs.append((start, cursor - start))
        }
        var following: [Int: Int] = [:]
        var next = Array<Int?>(repeating: nil, count: runs.count)
        for index in runs.indices.reversed() {
            next[index] = following[runs[index].width]
            following[runs[index].width] = index
        }
        var index = 0
        arguments.advance(to: segment.lowerBound)
        while index < runs.count {
            let run = runs[index]
            arguments.advance(to: run.start, accepting: { !isEscaped($0) })
            // An accent inside an emoticon can finish an already-open span,
            // but cannot open one and take the backtick of a later code example.
            if arguments.strings.contains(run.start) || isEscaped(run.start)
                || (run.width == 1 && isParentheticalAccent(at: run.start, in: segment)) {
                index += 1
                continue
            }
            if let close = next[index] {
                ranges.append(NSRange(location: run.start, length: runs[close].start + run.width - run.start))
                arguments.advance(to: runs[close].start + run.width)
                index = close + 1
            } else if isStreaming {
                ranges.append(NSRange(location: run.start, length: segment.upperBound - run.start))
                arguments.advance(to: segment.upperBound)
                break
            } else { index += 1 }
        }
        arguments.advance(to: segment.upperBound, accepting: { !isEscaped($0) })
    }

    /// Only a tool tag reached in prose owns JSON arguments. String contents
    /// cannot open Markdown spans or issue a second control inside the payload.
    private struct ToolArguments {
        private static let opening = try! NSRegularExpression(pattern: #"<(?:kg|ks-image)>\s*\{"#, options: [.caseInsensitive])
        private static let token = try! NSRegularExpression(pattern: #""(?:\\[^\r\n]|[^"\\\r\n])*(?:"|\\?(?=[\r\n]|\z))|[{}<]"#)
        private let source: String
        private lazy var openings: ArraySlice<NSTextCheckingResult> = {
            guard source.utf8.contains(0x3C) else { return [] }
            return Self.opening.matches(in: source, range: NSRange(source.startIndex..., in: source))[...]
        }()
        private(set) var strings = IndexSet()

        init(_ source: String) {
            self.source = source
        }

        mutating func advance(to limit: Int, accepting: (Int) -> Bool = { _ in false }) {
            while let opening = openings.first, opening.range.location < limit {
                openings.removeFirst()
                guard accepting(opening.range.location) else { continue }
                let text = source as NSString
                let start = NSMaxRange(opening.range)
                var end = text.length
                var depth = 1
                let range = NSRange(location: start, length: end - start)
                Self.token.enumerateMatches(in: source, range: range) { token, _, stop in
                    guard let token = token?.range else { return }
                    switch text.character(at: token.location) {
                    case 0x22: strings.insert(integersIn: token.location..<NSMaxRange(token))
                    case 0x7B: depth += 1
                    case 0x7D: depth -= 1
                    default: depth = 0 // A raw '<' starts markup outside a malformed object.
                    }
                    if depth == 0 { end = token.location; stop.pointee = true }
                }
                while let next = openings.first, next.range.location < end { openings.removeFirst() }
            }
        }
    }

    private func isParentheticalAccent(at tick: Int, in segment: Range<Int>) -> Bool {
        let left = units[segment.lowerBound..<tick]
        let right = units[(tick + 1)..<segment.upperBound]
        let before = left.reversed().first { !Self.isHorizontalSpace($0) }
        // A kaomoji can decorate the cheek after its grave accent, e.g.
        // (*´▽`*). The star is part of the face, not an open code span.
        let after = right.first { !Self.isHorizontalSpace($0) && $0 != 42 }
        func category(_ unit: UInt16?) -> Unicode.GeneralCategory? {
            unit.flatMap(Unicode.Scalar.init)?.properties.generalCategory
        }
        if right.first == 65, let open = left.suffix(48).lastIndex(where: { $0 == 40 || $0 == 0xFF08 }),
           MarkdownKaomoji.isSweatFace(Array(String(decoding: units[(open + 1)..<tick], as: UTF16.self))[...]) {
            return true
        }
        let atEdge = category(after) == .closePunctuation || category(before) == .openPunctuation
        guard atEdge || after.map({ $0 > 127 }) == true else { return false }

        func isBoundary(_ unit: UInt16) -> Bool {
            let kind = category(unit)
            return unit == 96 || Self.isNewline(unit) || kind == .openPunctuation || kind == .closePunctuation
        }
        // In (*´︶`*) the mouth itself is Unicode closing punctuation.
        // Only look past an inner bracket for a short, verified accent face.
        if left.count >= 2, units[tick - 2] == 0x00B4,
           category(before) == .closePunctuation || category(before) == .openPunctuation,
           let start = left.suffix(48).lastIndex(where: { $0 == 40 || $0 == 0xFF08 }),
           let end = right.prefix(48).firstIndex(where: { $0 == 41 || $0 == 0xFF09 }),
           end - start <= 48, units[end] == units[start] + 1 {
            let chars = Array(String(decoding: units[(start + 1)..<end], as: UTF16.self))
            if MarkdownKaomoji.isFace(chars[...]) { return true }
        }
        guard let open = left.lastIndex(where: isBoundary), category(units[open]) == .openPunctuation,
              let close = right.firstIndex(where: isBoundary), category(units[close]) == .closePunctuation else { return false }
        let inside = String(decoding: units[(open + 1)..<close], as: UTF16.self)
        if close - open <= 48, MarkdownKaomoji.isFace(Array(inside)[...]) { return true }
        if !atEdge {
            // A face can repeat its opening cheek after the accent, as in (๑´ڡ`๑).
            // A second backtick or markup inside the parentheses still belongs to code.
            guard let cheek = units[(open + 1)..<tick].first(where: { !Self.isHorizontalSpace($0) }),
                  right[..<close].filter({ !Self.isHorizontalSpace($0) }).elementsEqual([cheek]) else { return false }
        }
        // An unfinished inline example around a tag still owns its contents.
        if inside.contains("<"), inside.range(of: #"<[!/?A-Za-z]"#, options: .regularExpression) != nil { return false }
        let content = inside.unicodeScalars.filter { $0.value != 96 && !$0.properties.isWhitespace }
        let marks = content.filter { CharacterSet.symbols.contains($0) || CharacterSet.punctuationCharacters.contains($0) }
        return marks.contains { !$0.isASCII } || (!marks.isEmpty && marks.count == content.count)
    }

    private static func contentStart(_ line: Line, units: [UInt16]) -> (index: Int, indentation: Int, quoteDepth: Int) {
        var cursor = line.start
        var indentation = 0
        var quotes = 0
        while cursor < line.contentEnd {
            if units[cursor] == 32 { indentation += 1; cursor += 1 }
            else if units[cursor] == 9 { indentation += 4; cursor += 1 }
            else if units[cursor] == 62 {
                quotes += 1; cursor += 1; indentation = 0
                if cursor < line.contentEnd, units[cursor] == 32 { cursor += 1 }
            } else { break }
        }
        // A fence may start on the first line of a list item.
        var afterList = cursor
        if afterList < line.contentEnd, [42, 43, 45].contains(units[afterList]) { afterList += 1 }
        else {
            while afterList < line.contentEnd, (48...57).contains(units[afterList]) { afterList += 1 }
            if afterList > cursor, afterList < line.contentEnd, [41, 46].contains(units[afterList]) { afterList += 1 }
            else { afterList = cursor }
        }
        if afterList > cursor, afterList < line.contentEnd, isHorizontalSpace(units[afterList]) {
            cursor = afterList + 1
            while cursor < line.contentEnd, isHorizontalSpace(units[cursor]) { cursor += 1 }
        }
        return (cursor, indentation, quotes)
    }

    private static func isHorizontalSpace(_ unit: UInt16) -> Bool { unit == 32 || unit == 9 }
    private static func isNewline(_ unit: UInt16) -> Bool { [10, 13, 11, 12, 0x85, 0x2028, 0x2029].contains(unit) }

    static func removing(_ ranges: [NSRange], from source: String) -> String {
        guard !ranges.isEmpty else { return source }
        let text = source as NSString
        var output = ""
        var cursor = 0
        for range in ranges {
            output += text.substring(with: NSRange(location: cursor, length: range.location - cursor))
            cursor = NSMaxRange(range)
        }
        return output + text.substring(from: cursor)
    }

    static func hidingTrailingPrefix(in source: String, prefixes: [String]) -> String {
        let maximum = prefixes.map(\.count).max() ?? 0
        // A marker beginning any earlier would already exceed the longest
        // candidate. Keep Character boundaries for composed input.
        guard let start = source.suffix(maximum).lastIndex(of: "<") else { return source }
        let tail = source[start...]
        guard prefixes.contains(where: { $0.hasPrefix(tail.lowercased()) }),
              MarkdownLiteralRanges(source, isStreaming: true).allowsMarker(at: start.utf16Offset(in: source)) else { return source }
        return String(source[..<start])
    }

    static func hidingIncompleteMarker(in source: String, opening: String, closing: String,
                                       caseInsensitive: Bool = false) -> String {
        let options: String.CompareOptions = caseInsensitive ? [.backwards, .caseInsensitive] : [.backwards]
        if let start = source.range(of: opening, options: options)?.lowerBound,
           MarkdownLiteralRanges(source, isStreaming: true).allowsMarker(at: start.utf16Offset(in: source)),
           source[start...].range(of: closing, options: caseInsensitive ? [.caseInsensitive] : []) == nil {
            return String(source[..<start])
        }
        return hidingTrailingPrefix(in: source, prefixes: [opening])
    }

    static func trimmingTrailingWhitespace(_ source: String) -> String {
        trim(source, literals: MarkdownLiteralRanges(source, isStreaming: true), leading: false)
    }

    private static func trim(_ source: String, literals: MarkdownLiteralRanges, leading: Bool) -> String {
        var start = source.startIndex
        var end = source.endIndex
        var startOffset = 0
        var endOffset = source.utf16.count
        let firstLiteral = literals.ranges.first?.location ?? endOffset
        let lastLiteral = literals.ranges.last.map(NSMaxRange) ?? 0
        if leading {
            while start < end, startOffset < firstLiteral, source[start].isWhitespace {
                startOffset += source[start].utf16.count
                start = source.index(after: start)
            }
        }
        while end > start, endOffset > lastLiteral {
            let previous = source.index(before: end)
            guard source[previous].isWhitespace else { break }
            endOffset -= source[previous].utf16.count
            end = previous
        }
        return String(source[start..<end])
    }

    // Literal ranges only protect text from whitespace changes. If trimming,
    // normalizing line endings and folding blank lines would all be no-ops,
    // the original text is already the result, with or without code spans.
    private static func hasCleanDisplayWhitespace(_ text: String) -> Bool {
        let whitespace = CharacterSet.whitespacesAndNewlines
        guard let first = text.unicodeScalars.first, let last = text.unicodeScalars.last else { return true }
        guard !whitespace.contains(first), !whitespace.contains(last),
              text.first?.isWhitespace != true, text.last?.isWhitespace != true else { return false }

        var lineFeeds = 0
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                lineFeeds += 1
                if lineFeeds > 2 { return false }
            } else {
                // Let the full parser handle other line endings and any
                // possibly blank indented line, including Unicode whitespace.
                if scalar.value <= 0x2029, isNewline(UInt16(scalar.value)) { return false }
                if lineFeeds > 0, whitespace.contains(scalar) { return false }
                lineFeeds = 0
            }
        }
        return true
    }

    /// Preserve code indentation, blank lines and line endings byte-for-byte.
    /// Keep the established prose whitespace cleanup outside literal regions.
    static func cleaningDisplayWhitespace(_ source: String) -> String {
        if hasCleanDisplayWhitespace(source) { return source }
        let literals = MarkdownLiteralRanges(source, isStreaming: true)
        let original = source as NSString
        var output = ""
        var previousBlank = false
        var rangeIndex = 0
        for line in literals.lines {
            while rangeIndex < literals.ranges.count, NSMaxRange(literals.ranges[rangeIndex]) <= line.start { rangeIndex += 1 }
            let literal = rangeIndex < literals.ranges.count && literals.ranges[rangeIndex].location < line.end
            if literal {
                output += original.substring(with: NSRange(location: line.start, length: line.end - line.start))
                previousBlank = false
            } else {
                let body = original.substring(with: NSRange(location: line.start, length: line.contentEnd - line.start))
                let blank = body.trimmingCharacters(in: .whitespaces).isEmpty
                if !blank || !previousBlank { output += body + (line.end > line.contentEnd ? "\n" : "") }
                previousBlank = blank
            }
        }
        guard !literals.ranges.isEmpty else { return output.trimmingCharacters(in: .whitespacesAndNewlines) }
        return trim(output, literals: MarkdownLiteralRanges(output, isStreaming: true), leading: true)
    }
}

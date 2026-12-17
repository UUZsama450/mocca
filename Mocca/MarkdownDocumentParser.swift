import Foundation
import Markdown

struct MarkdownRenderBlock: Identifiable, Hashable {
    enum Kind: Hashable {
        case text(String)
        case heading(level: Int, text: String)
        case list([MarkdownListEntry])
        case horizontalRule
        case code(language: String, code: String, isClosed: Bool)
        case table(MarkdownTableContent)
    }

    let id: Int
    var kind: Kind
    var layout = MarkdownBlockLayout()
}

/// Containers describe layout, not another Markdown document. A quote can
/// decorate any block, including an interactive table or code viewer.
struct MarkdownBlockLayout: Hashable {
    var quoteDepth = 0
    var listDepth = 0
    var parentMarker: String?
}

struct MarkdownListEntry: Hashable {
    let marker: String
    var content: String
    let isOrdered: Bool
    var depth = 0
}

/// Converts both live and completed Markdown into native transcript blocks.
enum MarkdownDocumentParser {
    static func blocks(in source: String) -> [MarkdownRenderBlock]? {
        parse(DocumentSource(source), stream: nil)
    }

    /// The file reader lays out visible sections lazily. Keep every top-level
    /// container intact and give each section its own source for TextKit caches.
    struct FileSection: Sendable {
        let source: String
        let blocks: [MarkdownRenderBlock]
    }

    static func fileSections(in source: String) -> [FileSection]? {
        let input = DocumentSource(source)
        var cuts = [(byte: 0, block: 0)]
        guard let blocks = parse(input, stream: nil, sectionBreak: { byte, block in
            cuts.append((byte, block))
        }), !blocks.isEmpty else { return nil }
        if cuts.count == 1 { return [FileSection(source: source, blocks: blocks)] }
        cuts.append((input.bytes.count, blocks.count))
        return zip(cuts, cuts.dropFirst()).map { start, end in
            FileSection(source: input.text(start.byte..<end.byte),
                        blocks: Array(blocks[start.block..<end.block]))
        }
    }

    // Store one unstyled snapshot per active reply. A transient emphasis preview
    // is applied to a copy by the view and cannot reach the next update.
    final class Stream {
        fileprivate var parsed: [MarkdownRenderBlock]?
        fileprivate var boundary: Boundary?
        fileprivate var previewsListStart = false
        private var previous = ""
        private var previousMask: [UInt8] = []

        func blocks(in source: String, previewListStart: Bool = false) -> [MarkdownRenderBlock]? {
            let extends = source.utf8.starts(with: previous.utf8)
            if extends, source.utf8.count == previous.utf8.count,
               previewsListStart == previewListStart, let parsed { return parsed }

            previewsListStart = previewListStart
            let input = DocumentSource(source)
            // Appending a closing math delimiter can change the block mask
            // earlier in a reply. Only reuse byte-identical, still-masked input.
            if let mark = boundary, !extends ||
                !input.mask.prefix(mark.offset).elementsEqual(previousMask.prefix(mark.offset)) {
                boundary = nil
            }
            parsed = parse(input, stream: self)
            if parsed == nil { boundary = nil }
            previous = source
            previousMask = input.mask
            return parsed
        }
    }

    fileprivate struct Boundary {
        let offset: Int
        let line: Int
        let count: Int
        let prose: Range<Int>?
    }

    private static func parse(_ original: DocumentSource, stream: Stream?,
                              sectionBreak: ((Int, Int) -> Void)? = nil) -> [MarkdownRenderBlock]? {
        let mark = stream?.boundary
        var input = original
        input.firstLine = mark?.line ?? 0
        let start = mark?.offset ?? 0
        let source = start == 0 ? input.blockSource : String(decoding: input.mask[start...], as: UTF8.self)
        let document = Document(parsing: source, options: [.disableSmartOpts])
        var blocks: [MarkdownRenderBlock] = []
        if let mark, let cached = stream?.parsed { blocks = Array(cached.prefix(mark.count)) }
        var prose = mark?.prose
        var covered = start
        // Reference definitions can affect earlier lines of a document.
        let limit = stream == nil ? 0 : input.bytes.firstIndex(of: 91) ?? input.bytes.count

        func append(_ kind: MarkdownRenderBlock.Kind, _ layout: MarkdownBlockLayout = .init()) {
            blocks.append(MarkdownRenderBlock(id: blocks.count, kind: kind, layout: layout))
        }
        func flushProse() {
            if let range = prose { append(.text(input.text(range))) }
            prose = nil
        }

        // Only code crossed by a mask needs a pristine tree. Read all such
        // nodes in one pass, retaining cmark's handling of tabs, nested
        // containers, blank lines and line endings. Never copy a masked body.
        var originalLine = 1
        var originalSpan = start..<start
        var originals: [Int: CodeBlock]?
        func originalCode(_ node: CodeBlock, _ range: Range<Int>) -> CodeBlock? {
            guard !input.bytes[range].elementsEqual(input.mask[range]) else { return node }
            guard let line = node.range?.lowerBound.line else { return nil }
            if originals == nil {
                var found: [Int: CodeBlock] = [:]
                let original = Document(parsing: input.text(originalSpan), options: [.disableSmartOpts])
                var pending = Array(original.children)
                while let block = pending.popLast() {
                    if let code = block as? CodeBlock, let n = code.range?.lowerBound.line {
                        found[n] = code
                    } else if block is BlockQuote || block is ListItem || block is OrderedList || block is UnorderedList {
                        pending.append(contentsOf: block.children)
                    }
                }
                originals = found
            }
            return originals?[line - originalLine + 1]
        }

        // Only a still-open underline at the end of the reply can turn into a
        // bullet. Containers keep their normal paragraph and marker layout.
        func pendingParagraph(_ node: any Markup, range: Range<Int>? = nil,
                              quoteDepth: Int = 0) -> Range<Int>? {
            guard stream?.previewsListStart == true, (node as? Heading)?.level == 2,
                  let span = range ?? input.bounds(node),
                  let end = input.paragraphEndBeforePendingBullet(in: span, quoteDepth: quoteDepth)
            else { return nil }
            return span.lowerBound..<end
        }

        var missingRange = false
        func emitList(_ list: any Markup, _ layout: MarkdownBlockLayout) {
            let first = (list as? OrderedList)?.startIndex
            var entries: [MarkdownListEntry] = []
            func flush() {
                guard !entries.isEmpty else { return }
                var parent = layout
                parent.parentMarker = nil
                append(.list(entries), parent)
                entries = []
            }
            for (index, child) in list.children.enumerated() {
                guard let item = child as? ListItem, let span = input.bounds(item) else { missingRange = true; return }
                let marker = first.map { "\($0 + UInt(index))." } ?? "•"
                var children = item.children.makeIterator()
                guard let initial = children.next() else {
                    // An unfinished "4." or "-" belongs to this item only.
                    // Its original spelling must also survive Stop and reopen.
                    flush()
                    append(.text(input.content(span, in: layout).trimmingCharacters(in: .whitespacesAndNewlines)), layout)
                    continue
                }
                let prefix = item.checkbox.map { $0 == .checked ? "[x] " : "[ ] " } ?? ""
                let paragraph: Range<Int>?
                if initial is Paragraph {
                    guard let r = input.bounds(initial) else { missingRange = true; return }
                    paragraph = r
                } else {
                    paragraph = pendingParagraph(initial, quoteDepth: layout.quoteDepth)
                }
                let value = paragraph.map { input.content($0, in: layout) } ?? ""
                entries.append(.init(marker: marker, content: prefix + value,
                                     isOrdered: first != nil, depth: layout.listDepth))
                var body = layout
                body.listDepth += 1
                body.parentMarker = marker
                var next: (any Markup)? = paragraph == nil ? initial : children.next()
                while let part = next {
                    flush()
                    guard let r = input.bounds(part) else { missingRange = true; return }
                    emit(part, range: r, layout: body)
                    next = children.next()
                }
            }
            flush()
        }

        func emit(_ node: any Markup, range: Range<Int>, layout: MarkdownBlockLayout) {
            // Never let adversarial nesting exhaust the native stack.
            guard layout.quoteDepth + layout.listDepth < 48 else {
                append(.text(input.text(range)), layout)
                return
            }
            switch node {
            case let heading as Heading:
                if let r = pendingParagraph(heading, range: range, quoteDepth: layout.quoteDepth) {
                    append(.text(input.content(r, in: layout)), layout)
                    return
                }
                let value = input.inlineSource(heading) ?? input.content(range, in: layout)
                append(.heading(level: heading.level, text: value), layout)
            case is BlockQuote:
                var inside = layout
                inside.quoteDepth += 1
                for child in node.children {
                    guard let r = input.bounds(child) else { missingRange = true; return }
                    emit(child, range: r, layout: inside)
                }
            case is UnorderedList, is OrderedList:
                emitList(node, layout)
            case let table as Markdown.Table:
                let alignments: [MarkdownTableColumnAlignment] = table.columnAlignments.map {
                    switch $0 {
                    case .right: .trailing
                    case .center: .center
                    default: .leading
                    }
                }
                let rows = table.body.children.compactMap { input.tableRow($0, width: alignments.count) }
                guard let head = input.tableRow(table.head, width: alignments.count),
                      rows.count == table.body.childCount else {
                    append(.text(input.content(range, in: layout)), layout)
                    return
                }
                append(.table(.init(header: head, alignments: alignments, rows: rows)), layout)
            case let code as CodeBlock:
                let clean = originalCode(code, range)
                let raw = input.content(range, in: layout)
                let body = clean?.code ?? raw
                append(.code(language: clean?.language ?? "",
                             code: body.hasSuffix("\n") ? String(body.dropLast()) : body,
                             isClosed: codeIsClosed(raw)), layout)
            case is ThematicBreak:
                append(.horizontalRule, layout)
            default:
                append(.text(input.content(range, in: layout)), layout)
            }
        }

        // Reference definitions are consumed without visible AST nodes. Keep
        // such gaps with nearby prose; never reparse unrelated earlier blocks.
        func preserveGap(to upper: Int) {
            guard covered < upper, !input.onlyWhitespace(in: covered..<upper) else { return }
            let slice = input.bytes[covered..<upper]
            guard let lo = slice.firstIndex(where: { $0 != 10 && $0 != 13 }),
                  let hi = slice.lastIndex(where: { $0 != 10 && $0 != 13 }) else { return }
            prose = (prose?.lowerBound ?? lo)..<(hi + 1)
        }

        var sectionStart = 0, firstBlock = 0
        for node in document.children {
            guard let range = input.bounds(node), covered <= range.lowerBound else { return nil }
            preserveGap(to: range.lowerBound)
            if let sectionBreak,
               range.lowerBound - sectionStart >= 8_192 || blocks.count - firstBlock >= 12 {
                guard !Task.isCancelled else { return nil }
                flushProse()
                if blocks.count > firstBlock, let line = node.range?.lowerBound.line,
                   input.lineStarts[line - 1] >= covered {
                    // Include any leading indentation in the next raw row.
                    sectionStart = input.lineStarts[line - 1]
                    firstBlock = blocks.count
                    sectionBreak(sectionStart, firstBlock)
                }
            }
            covered = range.upperBound
            // Split only before a top-level node confirmed by swift-markdown,
            // after a blank line and with the opening line already complete.
            // Carry the open prose range so adjacent paragraphs remain one block.
            let offset = range.lowerBound
            if offset > start, offset <= limit, offset >= 2,
               // cmark would consume a paragraph-initial BOM as a file signature.
               !input.bytes[offset...].starts(with: [0xEF, 0xBB, 0xBF]),
               input.bytes[offset - 1] == 10, input.bytes[offset - 2] == 10,
               let line = node.range?.lowerBound.line,
               input.firstLine + line < input.lineStarts.count {
                stream?.boundary = Boundary(offset: offset, line: input.firstLine + line - 1,
                                            count: blocks.count, prose: prose)
            }
            // A trailing "-" can still become the first bullet. Keep this paragraph
            // in the same prose run so both its font and its spacing stay put.
            if let r = pendingParagraph(node, range: range) {
                prose = (prose?.lowerBound ?? range.lowerBound)..<r.upperBound
                continue
            }
            if node is Paragraph || node is HTMLBlock {
                prose = (prose?.lowerBound ?? range.lowerBound)..<range.upperBound
                continue
            }
            flushProse()
            // Scope the pristine lookup to the enclosing block. A fence-like
            // string inside earlier display math must not capture this code.
            guard let line = node.range?.lowerBound.line else { return nil }
            originalLine = line
            originalSpan = input.lineStarts[input.firstLine + line - 1]..<range.upperBound
            originals = nil
            let before = blocks.count
            missingRange = false
            emit(node, range: range, layout: .init())
            if missingRange {
                // Do not silently omit a child with unavailable source offsets.
                blocks.removeSubrange(before...)
                append(.text(input.text(range)))
            }
        }
        preserveGap(to: input.bytes.count)
        flushProse()
        return blocks
    }

    private static func codeIsClosed(_ source: String) -> Bool {
        let firstBreak = source.firstIndex(where: \.isNewline)
        let opener = source[..<(firstBreak ?? source.endIndex)].drop(while: \.isWhitespace)
        guard let marker = opener.first, marker.asciiValue == 96 || marker == "~" else { return true }
        let length = opener.prefix(while: { $0 == marker }).count
        guard firstBreak != nil, let lastBreak = source.lastIndex(where: \.isNewline) else { return false }
        let closer = source[source.index(after: lastBreak)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return closer.count >= length && closer.allSatisfy { $0 == marker }
    }
}

private struct DocumentSource {
    let bytes: [UInt8]
    let mask: [UInt8]
    let blockSource: String
    let lineStarts: [Int]
    var firstLine = 0

    init(_ source: String) {
        bytes = Array(source.utf8)
        if let protected = MarkdownTableParser.mask(in: source, bytes: bytes) {
            mask = protected
            blockSource = String(decoding: protected, as: UTF8.self)
        } else {
            mask = bytes
            blockSource = source
        }
        var starts = [0]
        for (i, byte) in bytes.enumerated() where byte == 10 || (byte == 13 && (i + 1 == bytes.count || bytes[i + 1] != 10)) {
            starts.append(i + 1)
        }
        lineStarts = starts
    }

    func text(_ bounds: Range<Int>) -> String { String(decoding: bytes[bounds], as: UTF8.self) }

    func paragraphEndBeforePendingBullet(in range: Range<Int>, quoteDepth: Int) -> Int? {
        guard range.upperBound == bytes.count, let start = lineStarts.last,
              start > range.lowerBound else { return nil }
        var line = bytes[start...].drop(while: { $0 == 32 || $0 == 9 })
        for _ in 0..<quoteDepth {
            guard line.first == 62 else { return nil } // '>'
            line = line.dropFirst().drop(while: { $0 == 32 || $0 == 9 })
        }
        guard line.first == 45, line.dropFirst().allSatisfy({ $0 == 32 || $0 == 9 }) else { return nil }
        let crlf = start >= 2 && bytes[start - 2] == 13 && bytes[start - 1] == 10
        return start - (crlf ? 2 : 1)
    }

    func onlyWhitespace(in bounds: Range<Int>) -> Bool {
        bytes[bounds].allSatisfy { $0 == 32 || $0 == 9 || $0 == 10 || $0 == 13 }
    }

    func bounds(_ markup: any Markup) -> Range<Int>? {
        guard let range = markup.range else { return nil }
        func offset(_ location: SourceLocation) -> Int? {
            let line = firstLine + location.line - 1
            guard lineStarts.indices.contains(line), location.column > 0 else { return nil }
            let result = lineStarts[line] + location.column - 1
            let limit = line + 1 < lineStarts.count ? lineStarts[line + 1] : bytes.count
            return result <= limit ? result : nil
        }
        guard let start = offset(range.lowerBound), let end = offset(range.upperBound), start <= end else { return nil }
        return start..<end
    }

    func inlineSource(_ node: any Markup) -> String? {
        guard let first = node.child(at: 0) else { return "" }
        guard let a = bounds(first) else { return nil }
        if node.childCount == 1 { return text(a) }
        guard let last = node.child(at: node.childCount - 1),
              let b = bounds(last), a.lowerBound <= b.upperBound else { return nil }
        return text(a.lowerBound..<b.upperBound)
    }

    // The first line starts at the node itself. Following lines may
    // contain the enclosing quote markers; remove only those prefixes.
    func content(_ range: Range<Int>, in layout: MarkdownBlockLayout) -> String {
        let raw = text(range)
        guard layout.quoteDepth > 0, bytes[range].contains(10) else { return raw }
        var lines = raw.components(separatedBy: "\n")
        for i in lines.indices.dropFirst() {
            var rest = lines[i][...]
            for _ in 0..<layout.quoteDepth {
                let trimmed = rest.drop(while: { $0 == " " || $0 == "\t" })
                guard trimmed.first == ">" else { break }
                rest = trimmed.dropFirst()
                if rest.first == " " || rest.first == "\t" { rest = rest.dropFirst() }
            }
            lines[i] = String(rest)
        }
        return lines.joined(separator: "\n")
    }

    func tableRow(_ node: any Markup, width: Int) -> [String]? {
        guard let row = bounds(node) else { return nil }
        return MarkdownTableParser.completedRow(bytes[row], mask: mask[row], width: width)
    }
}

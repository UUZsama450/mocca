import Foundation

enum MarkdownTableColumnAlignment: Hashable, Sendable {
    case leading
    case center
    case trailing
}

struct MarkdownTableContent: Hashable, Sendable {
    let header: [String]
    let alignments: [MarkdownTableColumnAlignment]
    let rows: [[String]]
}

/// Swift Markdown alone decides whether a row belongs to a table. Read cell
/// text from the original byte ranges, including escapes and inline markup.
enum MarkdownTableParser {
    private static func padded(_ cells: [String], width: Int) -> [String] {
        if cells.count == width { return cells }
        if cells.count > width { return Array(cells.prefix(width)) }
        return cells + Array(repeating: "", count: width - cells.count)
    }

    // Resolve a price ambiguity before cmark sees the header. Leave code,
    // escaped pipes and ordinary math (including $2 | 6$ in a full row)
    // masked. Only documents with a candidate pay for the second pass.
    static func mask(in source: String, bytes: [UInt8]) -> [UInt8]? {
        var candidates: [(index: Int, numericOnly: Bool)] = []
        guard var mask = MarkdownMathSyntax.blockMask(in: source, bytes: bytes,
                                                      possiblePriceBreak: { candidates.append(($0, $1)) }) else { return nil }
        guard !candidates.isEmpty else { return mask }

        func restore(_ row: ArraySlice<UInt8>, width: Int, breaks: ArraySlice<(index: Int, numericOnly: Bool)>) {
            let count = cells(row, mask: mask[row.indices])?.count ?? 1
            var needed = width - count
            guard needed > 0 else { return }
            // Prefer a labelled price to an ambiguous divisibility expression.
            for numericOnly in [false, true] {
                for candidate in breaks where candidate.numericOnly == numericOnly {
                    mask[candidate.index] = 124
                    needed -= 1
                    if needed == 0 { return }
                }
            }
        }
        let lines = bytes.split(omittingEmptySubsequences: false, whereSeparator: { $0 == 10 })
        var width = 0
        var remaining = candidates[...]
        for i in lines.indices {
            let line = lines[i]
            if line.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) { width = 0; continue }
            // This is a width hint for ambiguous dollar pairs, never a
            // second table grammar. In particular "- | -" may start a list.
            if i + 1 < lines.count {
                let next = withoutQuotePrefix(lines[i + 1])
                if next.contains(45), next.contains(124),
                   next.allSatisfy({ [9, 13, 32, 45, 58, 124].contains($0) }) {
                    width = cells(next, mask: next)?.count ?? 0
                }
            }
            guard let first = remaining.first, first.index < line.endIndex else { continue }
            let breaks = remaining.prefix(while: { $0.index < line.endIndex })
            restore(withoutQuotePrefix(line), width: width, breaks: breaks)
            remaining = remaining.dropFirst(breaks.count)
            if remaining.isEmpty { break }
        }
        return mask
    }

    // cmark decides which lines belong to a completed table and how many
    // columns it has. Its child byte columns may refer to unescaped text.
    // Use the same row reader for the header and the body.
    static func completedRow(_ bytes: ArraySlice<UInt8>, mask: ArraySlice<UInt8>, width: Int) -> [String] {
        let row = cells(bytes, mask: mask) ?? [trimmed(bytes)]
        return padded(row, width: width)
    }

    private static func cells(_ bytes: ArraySlice<UInt8>, mask: ArraySlice<UInt8>) -> [String]? {
        var cells: [String] = []
        var start = bytes.startIndex
        var escaped = false
        for i in mask.indices {
            if escaped { escaped = false; continue }
            if mask[i] == 92 { escaped = true; continue }
            if mask[i] == 124 {
                // Skip only a leading border, not an empty cell between pipes.
                let cell = trimmed(bytes[start..<i])
                if start != bytes.startIndex || !cell.isEmpty { cells.append(cell) }
                start = i + 1
            }
        }
        guard start > bytes.startIndex else { return nil }
        let last = trimmed(bytes[start...])
        if !last.isEmpty { cells.append(last) }
        return cells.isEmpty ? nil : cells
    }

    private static func trimmed(_ bytes: ArraySlice<UInt8>) -> String {
        var slice = bytes
        while let b = slice.first, b == 32 || b == 9 || b == 13 || b == 10 { slice = slice.dropFirst() }
        while let b = slice.last, b == 32 || b == 9 || b == 13 || b == 10 { slice = slice.dropLast() }
        return String(decoding: slice, as: UTF8.self)
    }

    private static func withoutQuotePrefix(_ line: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        line.drop(while: { $0 == 32 || $0 == 9 || $0 == 62 })
    }
}

import CryptoKit
import SwiftUI
import UIKit

/// Only used for an offscreen slice. Native self-sizing takes over when the row is displayed.
struct MarkdownSliceHeight: Equatable {
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let itemSpacing: CGFloat
    let gap: CGFloat
    let codeLimit: Int
    let collapsesCode: Bool

    init(_ preferences: UserPreferences) {
        fontSize = 18 * CGFloat(preferences.chatFontScale)
        lineSpacing = CGFloat(preferences.assistantMessageLineSpacing)
        itemSpacing = CGFloat(preferences.assistantMarkdownListItemSpacing)
        gap = MarkdownReadingRhythm.blockStackSpacing * CGFloat(preferences.assistantMarkdownBlockSpacingScale)
        codeLimit = max(1, preferences.autoCollapseCodeBlockLines)
        collapsesCode = preferences.autoCollapseCodeBlock
    }

    func estimate(_ blocks: [MarkdownRenderBlock], bodyWidth: CGFloat) -> CGFloat {
        // Estimate wrapping from narrow and wide text without creating a text view or measuring glyphs.
        func lines(_ text: String, width: CGFloat, size: CGFloat) -> Int {
            let columns = max(1, Int(width / (size * 0.5)))
            return max(1, text.split(separator: "\n", omittingEmptySubsequences: false).reduce(0) { count, line in
                let units = (line.utf8.count + line.utf16.count) / 2
                return count + max(1, (units + columns - 1) / columns)
            })
        }
        func textHeight(_ text: String, size: CGFloat, inset: CGFloat = 0) -> CGFloat {
            let n = CGFloat(lines(text, width: bodyWidth - inset, size: size))
            return n * size * 1.2 + (n - 1) * lineSpacing
        }

        var height = CGFloat(max(0, blocks.count - 1)) * gap
        for block in blocks {
            switch block.kind {
            case .text(let text):
                height += textHeight(text, size: fontSize)
            case .heading(let level, let text):
                height += textHeight(text, size: MarkdownReadingRhythm.headingSize(level: level, baseFontSize: fontSize))
            case .list(let entries):
                height += CGFloat(max(0, entries.count - 1)) * itemSpacing
                for entry in entries {
                    height += textHeight(entry.content, size: fontSize, inset: CGFloat(entry.depth + 1) * fontSize)
                }
            case .horizontalRule:
                height += MarkdownReadingRhythm.horizontalRuleVerticalSpacing * 2
            case .table(let table):
                let size = min(max(fontSize - 1.5, 13), 18)
                func rowHeight(_ row: [String]) -> CGFloat {
                    let n = CGFloat(row.reduce(1) { max($0, lines($1, width: 236, size: size)) })
                    return 18.5 + n * size * 1.2 + (n - 1) * lineSpacing
                }
                height += table.rows.reduce(rowHeight(table.header)) { $0 + rowHeight($1) }
            case .code(_, let code, _):
                let count = 1 + code.utf8.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
                let shown = collapsesCode ? min(count, codeLimit) : count
                height += 64 + CGFloat(shown) * (max(11, fontSize - 4) * 1.2 + 3)
                if count > codeLimit { height += 36 }
            }
        }
        return max(1, height)
    }
}

// The stable slice identity lets the native list preserve the visible content during self-sizing.
final class MarkdownViewportSlice {
    let id: UUID
    let index: Int
    let count: Int
    let blocks: [MarkdownRenderBlock]
    let sizing: MarkdownSliceHeight
    var isFirst: Bool { index == 0 }
    var isLast: Bool { index == count - 1 }
    private var lastWidth: CGFloat = 0
    private var lastHeight: CGFloat = 0

    init(messageID: UUID, index: Int, count: Int, blocks: [MarkdownRenderBlock], sizing: MarkdownSliceHeight) {
        // A completed message retains one model identity; its last slice serves the original bottom target.
        if index == count - 1 {
            id = messageID
        } else {
            let name = "mocca-markdown/\(messageID.uuidString)/\(blocks[0].id)"
            let digest = SHA256.hash(data: Data(name.utf8))
            id = digest.withUnsafeBytes { NSUUID(uuidBytes: $0.bindMemory(to: UInt8.self).baseAddress!) as UUID }
        }
        self.index = index
        self.count = count
        self.blocks = blocks
        self.sizing = sizing
    }

    @MainActor func height(for width: CGFloat) -> CGFloat {
        guard width > 0 else { return 240 }
        if width != lastWidth {
            lastHeight = sizing.estimate(blocks, bodyWidth: max(1, width - 36))
            lastWidth = width
        }
        return lastHeight
    }
}

private enum DisplaySliceKey: EnvironmentKey {
    static var defaultValue: MarkdownViewportSlice? { nil }
}

extension EnvironmentValues {
    var markdownViewportSlice: MarkdownViewportSlice? {
        get { self[DisplaySliceKey.self] }
        set { self[DisplaySliceKey.self] = newValue }
    }
}

@MainActor final class MarkdownViewportSlices {
    static let shared = MarkdownViewportSlices()
    static let enabled = true
    private final class Entry {
        let source: String
        let sizing: MarkdownSliceHeight
        let pieces: [MarkdownViewportSlice]?
        init(source: String, sizing: MarkdownSliceHeight, pieces: [MarkdownViewportSlice]?) {
            self.source = source
            self.sizing = sizing
            self.pieces = pieces
        }
    }
    private let cache: NSCache<NSUUID, Entry> = {
        let cache = NSCache<NSUUID, Entry>()
        cache.countLimit = 32
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private static let minimumWidgets = 12

    // Each table or code block occupies at least one marked or indented line.
    // An upper bound avoids building a Markdown tree for ordinary offscreen history.
    private func mayContainWidgets(_ text: String) -> Bool {
        var possibleLines = 0
        var countedLine = false
        var spaces = 0
        for byte in text.utf8 {
            if byte == 10 || byte == 13 {
                countedLine = false
                spaces = 0
                continue
            }
            guard !countedLine else { continue }
            spaces = byte == 32 ? spaces + 1 : 0
            guard spaces == 4 || byte == 9 || byte == 45 || byte == 96 || byte == 124 || byte == 126 else { continue }
            countedLine = true
            possibleLines += 1
            if possibleLines >= Self.minimumWidgets { return true }
        }
        return false
    }

    func pieces(for message: ChatMessage, preferences: UserPreferences) -> [MarkdownViewportSlice]? {
        guard Self.enabled, message.role == .assistant, message.status == .complete,
              message.attachments.isEmpty, message.reasoningSegments.isEmpty, message.toolEvents.isEmpty,
              message.replySegmentation == nil, message.text.utf8.count >= 2048 else { return nil }
        let sizing = MarkdownSliceHeight(preferences)
        let key = message.id as NSUUID
        if let old = cache.object(forKey: key), old.sizing == sizing, old.source == message.text { return old.pieces }
        let blocks = mayContainWidgets(message.text) ? MessageMarkdownView.completedBlocks(for: message.text) : []
        let widgets = blocks.indices.filter { index in
            switch blocks[index].kind {
            case .table, .code: return true
            default: return false
            }
        }
        var pieces: [MarkdownViewportSlice]?
        if widgets.count >= Self.minimumWidgets {
            let boundaries = [0] + stride(from: 1, to: widgets.count - 1, by: 2).map { widgets[$0] + 1 } + [blocks.count]
            pieces = zip(boundaries, boundaries.dropFirst()).enumerated().map { index, bounds in
                MarkdownViewportSlice(messageID: message.id, index: index, count: boundaries.count - 1,
                                     blocks: Array(blocks[bounds.0..<bounds.1]), sizing: sizing)
            }
        }
        cache.setObject(Entry(source: message.text, sizing: sizing, pieces: pieces), forKey: key,
                        cost: message.text.utf8.count + blocks.count * 24)
        return pieces
    }
}

import CoreText
import CryptoKit
import Foundation
import SwiftUI
import UIKit
import WebKit

@MainActor
private final class UnifiedTextMeasurementCache {
    static let shared = UnifiedTextMeasurementCache(capacity: 256)
    static let code = UnifiedTextMeasurementCache(capacity: 128)

    private let capacity: Int
    private var values: [String: CGSize] = [:]
    private var insertionOrder: [String] = []

    private init(capacity: Int) {
        self.capacity = capacity
    }

    func value(for key: String) -> CGSize? {
        values[key]
    }

    func insert(_ value: CGSize, for key: String) {
        if values[key] == nil {
            insertionOrder.append(key)
        }
        values[key] = value

        while insertionOrder.count > capacity {
            let evictedKey = insertionOrder.removeFirst()
            values.removeValue(forKey: evictedKey)
        }
    }
}

// These caches retain preparation results, never native views or TextKit layout.
// A small FIFO and a text-weight budget bound retention across conversation switches.
@MainActor
private final class SettledMarkdownPreparationCache: NSObject {
    static let shared = SettledMarkdownPreparationCache()

    struct ProseKey: Equatable {
        let signature: String
        let source: String
        let interfaceStyle: UIUserInterfaceStyle
        let contrast: UIAccessibilityContrast
    }

    struct TableKey: Equatable {
        let font: UIFont
        let headerFont: UIFont
        let table: MarkdownTableContent
        let assistant: Bool
    }

    private var prose: [(key: ProseKey, text: NSAttributedString, weight: Int)] = []
    // Keep short quote revisits from evicting existing long-prose entries.
    private var shortQuotes: [(key: ProseKey, text: NSAttributedString, weight: Int)] = []
    private var tables: [(key: TableKey, widths: [CGFloat], weight: Int)] = []
    private let maximumEntries = 4
    private let maximumTextWeight = 131_072

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(removeAll),
            name: UIApplication.didReceiveMemoryWarningNotification, object: nil
        )
    }

    @objc func removeAll() {
        prose.removeAll()
        shortQuotes.removeAll()
        tables.removeAll()
    }

    func prose(for key: ProseKey, make: () -> NSAttributedString) -> NSAttributedString {
        if let entry = prose.first(where: { $0.key == key }) { return entry.text }
        let text = make()
        let weight = key.source.utf16.count + text.length
        guard weight <= maximumTextWeight else { return text }

        // Rule/citation attachments have mutable, view-specific geometry. Keep
        // those on the existing builder path instead of sharing their instances.
        var containsAttachment = false
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, stop in
            if value != nil { containsAttachment = true; stop.pointee = true }
        }
        guard !containsAttachment else { return text }

        // The settled builder relinquishes this result. As required by
        // NSAttributedString, its attribute values are not mutated after
        // publication; each consumer still gets its own UITextView storage.
        let prepared = NSAttributedString(attributedString: text)
        while prose.count >= maximumEntries || prose.reduce(weight, { $0 + $1.weight }) > maximumTextWeight {
            prose.removeFirst()
        }
        prose.append((key, prepared, weight))
        return prepared
    }

    func shortQuote(for key: ProseKey, make: () -> NSAttributedString) -> NSAttributedString {
        if let entry = shortQuotes.first(where: { $0.key == key }) { return entry.text }
        let text = make()
        // Source plus output, in UTF-16 units; never retain native views/layout.
        let weight = key.source.utf16.count + text.length
        let budget = 8_192
        guard key.source.utf16.count < 2_048, weight <= budget else { return text }
        var containsAttachment = false
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, stop in
            if value != nil { containsAttachment = true; stop.pointee = true }
        }
        guard !containsAttachment else { return text }
        let prepared = NSAttributedString(attributedString: text)
        while shortQuotes.count >= maximumEntries || shortQuotes.reduce(weight, { $0 + $1.weight }) > budget {
            shortQuotes.removeFirst()
        }
        shortQuotes.append((key, prepared, weight))
        return prepared
    }

    func columnWidths(for key: TableKey, make: () -> [CGFloat]) -> [CGFloat] {
        if let entry = tables.first(where: { $0.key == key }) { return entry.widths }
        let widths = make()
        // Charge empty cells and row containers too; an empty but very large
        // matrix must not bypass the retention budget.
        let weight = key.table.header.reduce(0) { $0 + 16 + $1.utf16.count }
            + key.table.rows.reduce(0) { $0 + 16 + $1.reduce(0) { $0 + 16 + $1.utf16.count } }
        guard weight <= maximumTextWeight else { return widths }
        while tables.count >= maximumEntries || tables.reduce(weight, { $0 + $1.weight }) > maximumTextWeight {
            tables.removeFirst()
        }
        tables.append((key, widths, weight))
        return widths
    }
}

struct MessageCitationSource: Hashable, Identifiable {
    let index: Int
    let providerID: String
    let title: String
    let url: URL
    /// Non-nil only for sources owned by the current provider reply.
    var nativeReferenceIDs: [String]? = nil
    var isNativeCitation = false
    var useTextLabel = false

    var id: String {
        let base = "\(index):\(providerID)|\(url.absoluteString)"
        guard let nativeReferenceIDs else { return base }
        return base + "|\(isNativeCitation)|" + nativeReferenceIDs.joined(separator: ",")
    }

    var lookupKey: String {
        "\(index):\(providerID)"
    }

    var faviconKey: String {
        normalizedHost
    }

    var siteName: String {
        let host = normalizedHost
        return host.isEmpty ? (title.isEmpty ? ErrorLocalization.lookup("来源") : title) : host
    }

    private var normalizedHost: String {
        var host = url.host?.lowercased() ?? ""
        if host.hasPrefix("www.") {
            host.removeFirst(4)
        }
        return host
    }

    func matches(destination rawDestination: String) -> Bool {
        let destination = (rawDestination.removingPercentEncoding ?? rawDestination)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if destination.caseInsensitiveCompare(lookupKey) == .orderedSame
            || destination.caseInsensitiveCompare(providerID) == .orderedSame {
            return true
        }
        if let numericIndex = Int(destination), numericIndex == index {
            return true
        }
        guard let destinationURL = URL(string: destination) else { return false }
        return Self.normalizedURLString(destinationURL) == Self.normalizedURLString(url)
    }

    static func sources(from toolEvents: [ToolEvent]) -> [MessageCitationSource] {
        var sources: [MessageCitationSource] = []
        var seen = Set<String>()

        for event in toolEvents {
            guard let raw = event.resultText,
                  let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = object["items"] as? [[String: Any]] else {
                continue
            }

            for item in items {
                let index: Int
                if let value = item["index"] as? NSNumber {
                    index = value.intValue
                } else if let value = item["index"] as? String, let parsed = Int(value) {
                    index = parsed
                } else {
                    continue
                }
                guard let rawURL = item["url"] as? String,
                      let url = URL(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                      let scheme = url.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else {
                    continue
                }
                let providerID = (item["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !providerID.isEmpty else { continue }
                let source = MessageCitationSource(
                    index: index,
                    providerID: providerID,
                    title: item["title"] as? String ?? "",
                    url: url
                )
                let dedupeKey = source.lookupKey.lowercased() + "|" + Self.normalizedURLString(url)
                if seen.insert(dedupeKey).inserted {
                    sources.append(source)
                }
            }
        }
        return sources
    }

    static func sourcesByMessageID(
        from messages: [ChatMessage],
        retentionTurns: Int
    ) -> [UUID: [MessageCitationSource]] {
        var retainedSources: [(source: MessageCitationSource, userTurnsAfter: Int)] = []
        var result: [UUID: [MessageCitationSource]] = [:]

        for message in messages {
            if message.role == .user {
                for index in retainedSources.indices {
                    retainedSources[index].userTurnsAfter += 1
                }
                if retentionTurns >= 0 {
                    retainedSources.removeAll { $0.userTurnsAfter > retentionTurns }
                }
                continue
            }
            guard message.role == .assistant else { continue }

            let currentSources = sources(from: message.toolEvents)
            var combined = currentSources + retainedSources.map(\.source)
            var seen = Set<String>()
            combined.removeAll { !seen.insert($0.id.lowercased()).inserted }
            if !combined.isEmpty {
                result[message.id] = combined
            }

            for source in currentSources {
                retainedSources.removeAll {
                    $0.source.id.caseInsensitiveCompare(source.id) == .orderedSame
                }
                retainedSources.append((source, 0))
            }
        }
        return result
    }

    fileprivate static func normalizedURLString(_ url: URL) -> String {
        var value = url.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") {
            value.removeLast()
        }
        return value.lowercased()
    }
}

@MainActor
final class MessageCitationPreparationCache {
    private struct Row: Equatable {
        let id: UUID
        let role: ChatMessage.Role
        let results: [String]
        let native: [NativeSearchSource]

        static func == (lhs: Row, rhs: Row) -> Bool {
            // Canonically equivalent Unicode can still encode different URLs.
            lhs.id == rhs.id && lhs.role == rhs.role && lhs.native == rhs.native
                && lhs.results.elementsEqual(rhs.results) {
                    $0.utf8.elementsEqual($1.utf8)
                }
        }
    }

    private struct Input: Equatable {
        let conversationID: UUID
        let retentionTurns: Int
        let rows: [Row]
    }

    private var input: Input?
    private var prepared: [UUID: [MessageCitationSource]] = [:]

    func sourcesByMessageID(
        conversationID: UUID,
        from messages: [ChatMessage],
        retentionTurns: Int
    ) -> [UUID: [MessageCitationSource]] {
        // Ordinary chats need neither a snapshot nor citation bookkeeping.
        guard messages.contains(where: {
            $0.role == .assistant && ($0.nativeSearch?.sources.isEmpty == false
                || $0.toolEvents.contains { $0.resultText != nil })
        }) else {
            input = nil
            prepared = [:]
            return [:]
        }

        // Preserve row order, identities and roles for client result expiry.
        // Native sources stay local to one reply and never enter that retention window.
        // Body/reasoning updates can then reuse the last window's preparation.
        let next = Input(
            conversationID: conversationID,
            retentionTurns: retentionTurns,
            rows: messages.map {
                Row(id: $0.id, role: $0.role, results: $0.role == .assistant
                    ? $0.toolEvents.compactMap(\.resultText) : [],
                    native: $0.role == .assistant ? $0.nativeSearch?.sources ?? [] : [])
            }
        )
        if input == next { return prepared }
        prepared = MessageCitationSource.sourcesByMessageID(
            from: messages, retentionTurns: retentionTurns
        )
        for row in next.rows where !row.native.isEmpty {
            let links = row.native.enumerated().compactMap { i, source -> MessageCitationSource? in
                guard let url = NativeSearchSource.destination(source.url) else { return nil }
                return MessageCitationSource(
                    index: i + 1, providerID: "native-\(i)", title: source.title, url: url,
                    nativeReferenceIDs: source.referenceIDs, isNativeCitation: source.isCitation
                )
            }
            prepared[row.id, default: []].append(contentsOf: links)
        }
        input = next
        return prepared
    }
}

@MainActor
private final class CitationFaviconLoader {
    static let shared = CitationFaviconLoader()

    private let cache = NSCache<NSString, UIImage>()
    private let session: URLSession

    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 6
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = URLCache(
            memoryCapacity: 2_000_000,
            diskCapacity: 8_000_000
        )
        session = URLSession(configuration: configuration)
    }

    func image(for pageURL: URL) async -> UIImage? {
        guard let host = pageURL.host?.lowercased(), !host.isEmpty else { return nil }
        let key = NSString(string: host)
        if let cached = cache.object(forKey: key) {
            return cached
        }

        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/favicon.ico"
        guard let faviconURL = components.url else { return nil }

        var request = URLRequest(url: faviconURL)
        request.cachePolicy = .returnCacheDataElseLoad
        request.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<400).contains(http.statusCode),
              data.count <= 1_500_000,
              let image = UIImage(data: data) else {
            return nil
        }
        cache.setObject(image, forKey: key)
        return image
    }
}

@MainActor
enum DrawerHorizontalScrollGate {
    private static let scrollViews = NSHashTable<UIScrollView>.weakObjects()

    static func register(_ scrollView: UIScrollView) {
        scrollViews.add(scrollView)
    }

    static func unregister(_ scrollView: UIScrollView) {
        scrollViews.remove(scrollView)
    }

    static var ownsCurrentTouch: Bool {
        scrollViews.allObjects.contains { scrollView in
            let pan = scrollView.panGestureRecognizer
            return scrollView.window != nil
                && scrollView.isScrollEnabled
                && pan.isEnabled
                && pan.numberOfTouches > 0
        }
    }
}

/// Lets the root drawer defer only when the active finger is already owned by
/// a concrete native text selection. This stays imperative so selection-handle
/// movement does not publish SwiftUI state through the transcript.
@MainActor
enum DrawerTextSelectionInteractionGate {
    private static let textViews = NSHashTable<UITextView>.weakObjects()
    private static let dismissalControllers =
        NSMapTable<UIScrollView, TextSelectionDismissTapController>.weakToStrongObjects()

    fileprivate static func register(_ textView: UITextView) {
        textViews.add(textView)
        installDismissalControllerIfNeeded(for: textView)
    }

    fileprivate static func unregister(_ textView: UITextView) {
        textViews.remove(textView)
        for case let controller as TextSelectionDismissTapController in dismissalControllers.objectEnumerator()?.allObjects ?? [] {
            controller.edgeAutoscroll.unregister(textView)
        }
    }

    fileprivate static func cancelAutoscroll(in textView: UITextView) {
        for case let controller as TextSelectionDismissTapController in dismissalControllers.objectEnumerator()?.allObjects ?? [] {
            controller.edgeAutoscroll.cancelSelection(in: textView)
        }
    }

    static func cancelAutoscroll(in scrollView: UIScrollView) {
        dismissalControllers.object(forKey: scrollView)?.edgeAutoscroll.cancel()
    }

    static var ownsCurrentTouch: Bool {
        if (dismissalControllers.objectEnumerator()?.allObjects ?? []).contains(where: {
            ($0 as? TextSelectionDismissTapController)?.edgeAutoscroll.ownsSelectionDrag == true
        }) { return true }
        return textViews.allObjects.contains { $0.ownsCurrentSelectionTouch }
    }

    fileprivate static func hasActiveSelection(in scrollView: UIScrollView) -> Bool {
        textViews.allObjects.contains { textView in
            textView.window != nil
                && textView.isDescendant(of: scrollView)
                && textView.selectedRange.length > 0
        }
    }

    fileprivate static func dismissSelections(
        outside tapRecognizer: UITapGestureRecognizer,
        in scrollView: UIScrollView
    ) {
        for textView in textViews.allObjects where
            textView.window != nil
                && textView.isDescendant(of: scrollView)
                && textView.selectedRange.length > 0 {
            let point = tapRecognizer.location(in: textView)
            guard !textView.isPointNearSelection(point) else { continue }
            textView.clearSelection()
        }
    }

    private static func installDismissalControllerIfNeeded(
        for textView: UITextView
    ) {
        guard let scrollView = enclosingScrollView(of: textView) else { return }
        let controller: TextSelectionDismissTapController
        if let existing = dismissalControllers.object(forKey: scrollView) {
            controller = existing
        } else {
            controller = TextSelectionDismissTapController(scrollView: scrollView)
            dismissalControllers.setObject(controller, forKey: scrollView)
        }
        controller.edgeAutoscroll.register(textView)
    }

    private static func enclosingScrollView(of textView: UIView) -> UIScrollView? {
        // Code lives inside a horizontal scroller. Observe the outer transcript
        // so a tap outside that scroller can end its selection too.
        var outermostScrollView: UIScrollView?
        var ancestor = textView.superview
        while let current = ancestor {
            if let scrollView = current as? UIScrollView {
                outermostScrollView = scrollView
            }
            ancestor = current.superview
        }
        return outermostScrollView
    }
}

/// Observes transcript taps without cancelling UIKit's native text gestures.
/// A tap outside every existing selection clears only the stale selectedRange;
/// taps on selected text or its handles remain fully owned by UITextView.
@MainActor
private final class TextSelectionDismissTapController: NSObject, UIGestureRecognizerDelegate {
    let edgeAutoscroll: TextSelectionEdgeAutoscroll
    private weak var scrollView: UIScrollView?
    private var tapRecognizer: UITapGestureRecognizer?

    init(scrollView: UIScrollView) {
        self.scrollView = scrollView
        edgeAutoscroll = TextSelectionEdgeAutoscroll(scrollView: scrollView)
        super.init()

        let tapRecognizer = UITapGestureRecognizer(
            target: self,
            action: #selector(handleTap(_:))
        )
        tapRecognizer.cancelsTouchesInView = false
        tapRecognizer.delaysTouchesBegan = false
        tapRecognizer.delaysTouchesEnded = false
        tapRecognizer.delegate = self
        scrollView.addGestureRecognizer(tapRecognizer)
        self.tapRecognizer = tapRecognizer
    }

    @objc
    private func handleTap(_ tapRecognizer: UITapGestureRecognizer) {
        guard tapRecognizer.state == .ended, let scrollView else { return }
        DrawerTextSelectionInteractionGate.dismissSelections(
            outside: tapRecognizer,
            in: scrollView
        )
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // This contact may create a new native selection before its tap ends.
        // Only a contact that began with an existing selection may dismiss it.
        guard let scrollView else { return false }
        return DrawerTextSelectionInteractionGate.hasActiveSelection(in: scrollView)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let scrollView else { return false }
        return DrawerTextSelectionInteractionGate.hasActiveSelection(in: scrollView)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

struct DrawerHorizontalScrollProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> DrawerHorizontalScrollProbeView {
        DrawerHorizontalScrollProbeView()
    }

    func updateUIView(_ uiView: DrawerHorizontalScrollProbeView, context: Context) {
        uiView.scheduleResolution()
    }

    static func dismantleUIView(
        _ uiView: DrawerHorizontalScrollProbeView,
        coordinator: ()
    ) {
        uiView.unregisterResolvedScrollView()
    }
}

final class DrawerHorizontalScrollProbeView: UIView {
    weak var resolvedScrollView: UIScrollView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        scheduleResolution()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            unregisterResolvedScrollView()
        } else {
            scheduleResolution()
        }
    }

    func scheduleResolution() {
        if let resolvedScrollView,
           resolvedScrollView.window != nil,
           window != nil {
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.resolveScrollView()
        }
    }

    func unregisterResolvedScrollView() {
        if let resolvedScrollView {
            DrawerHorizontalScrollGate.unregister(resolvedScrollView)
        }
        resolvedScrollView = nil
    }

    private func resolveScrollView() {
        var ancestor = superview
        while let current = ancestor {
            if let scrollView = current as? UIScrollView {
                if resolvedScrollView !== scrollView {
                    unregisterResolvedScrollView()
                    resolvedScrollView = scrollView
                    DrawerHorizontalScrollGate.register(scrollView)
                }
                return
            }
            ancestor = current.superview
        }
        unregisterResolvedScrollView()
    }
}

enum MarkdownReadingRhythm {
    static func headingSize(level: Int, baseFontSize: CGFloat) -> CGFloat {
        let legacyBaseSize: CGFloat
        switch level {
        case 1: legacyBaseSize = 26
        case 2: legacyBaseSize = 22
        case 3: legacyBaseSize = 20
        case 4: legacyBaseSize = 16
        case 5: legacyBaseSize = 15
        default: legacyBaseSize = 14
        }
        return legacyBaseSize * (baseFontSize / 15.7)
    }


    static let layoutSignature = "reading-rhythm-v8-native-math"

    // Keep ordinary lines compact while giving semantic Markdown blocks a
    // clearer visual hierarchy. These values are shared by the streaming and
    // completed render paths so completion does not reflow the transcript.
    static let blockStackSpacing: CGFloat = 14
    static let bodyBlockSpacing: CGFloat = 14
    static let headingBlockSpacing: CGFloat = 18
    static let quoteBlockSpacing: CGFloat = 16
    static let listBlockSpacing: CGFloat = 14
    static let compactListItemSpacing: CGFloat = 4
    static let horizontalRuleVerticalSpacing: CGFloat = 18
}

extension MarkdownDocumentParser.Stream: ObservableObject {}

struct MessageMarkdownView: View {
    @StateObject private var liveDocument = MarkdownDocumentParser.Stream()
    private enum NativeSelectionRoute {
        case unified
        case mixed
        case legacy
    }

    @Environment(\.markdownViewportSlice) private var markdownViewportSlice
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let text: String
    var fontSize: CGFloat = 17
    var lineSpacing: CGFloat = 4
    var listItemSpacing: CGFloat = MarkdownReadingRhythm.compactListItemSpacing
    var blockSpacingScale: CGFloat = 1
    var isUserMessage = false
    var isStreaming = false
    var fitsSingleLineBubble = false
    var isReasoningText = false
    var reasoningArrival: ReasoningTextArrival?
    var rendersMarkdown = true
    var assistantColors: AssistantTextColors? = nil
    var htmlRunnerEnabled = false
    var htmlRunnerAllowCurrentChat = false
    var htmlRunnerConversationID: UUID?
    var autoCollapseCodeBlock = false
    var collapsedCodeLineLimit = 2
    var codeBlockAppearance: CodeBlockAppearance = .system
    var fillsAvailableWidth = true
    var compactMaximumWidth: CGFloat?
    var allowsTextSelection = true
    var prefersUnifiedNativeSelection = false
    var preparesDisclosureContent = false
    var foregroundColor: Color = Color(uiColor: .label)
    var largeHeadingColor: Color?
    var smallHeadingColor: Color?
    var linkColor: Color?
    var selectionTintColor: Color = .accentColor
    var fontName: String?
    var onBlankLongPress: ((CGPoint) -> Void)?
    var versionFlashContext: VersionFlashTextContext?
    var versionFlashSegmentIndex: Int?
    var citationSources: [MessageCitationSource] = []
    var contentMutationContext: MessageContentMutationContext?

    @State private var citationFavicons: [String: UIImage] = [:]
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var switchControlEnabled

    private var blocks: [MarkdownRenderBlock] {
        markdownViewportSlice?.blocks ?? blocks(for: text)
    }

    private func blocks(for source: String) -> [MarkdownRenderBlock] {
        isStreaming
            ? MarkdownRenderCache.streamingBlocks(for: source, stream: liveDocument,
                                                  preview: rendersMarkdown && !isUserMessage)
            : MarkdownRenderCache.blocks(for: source)
    }

    private var resolvedBlockSpacingScale: CGFloat {
        min(max(blockSpacingScale, 0.5), 1.5)
    }

    private var resolvedListItemSpacing: CGFloat {
        min(max(listItemSpacing, 0), 12)
    }

    private var resolvedBlockStackSpacing: CGFloat {
        MarkdownReadingRhythm.blockStackSpacing * resolvedBlockSpacingScale
    }

    /// The renderer is not actor-isolated. Capture assistive presentation
    /// alongside the SwiftUI layout inputs, never consult UIKit from there.
    private var displayCitationSources: [MessageCitationSource] {
        guard !citationSources.isEmpty, voiceOverEnabled || switchControlEnabled else { return citationSources }
        return citationSources.map { source in
            var entry = source
            entry.useTextLabel = entry.nativeReferenceIDs != nil
            return entry
        }
    }

    private var citationRenderSignature: String {
        citationSources.map(\.id).joined(separator: "|")
            + "#"
            + citationFavicons.keys.sorted().joined(separator: "|")
            + (citationSources.isEmpty || !(voiceOverEnabled || switchControlEnabled) ? "" : "#spoken")
    }

    private var nativeTextLayoutPhaseID: String {
        isStreaming ? "streaming" : "settled"
    }

    private var resolvedCompactMaximumWidth: CGFloat? {
        compactMaximumWidth
    }

    private var compactProseWidthConfiguration: UserMessageCompactProseConfiguration? {
        guard compactMaximumWidth != nil,
              isUserMessage,
              !isStreaming else {
            return nil
        }
        let prose = compactProseForWidthMeasurement
        guard let prose else { return nil }
        let uiFont = AppFontStore.uiFont(postScriptName: fontName, size: fontSize)
        return UserMessageCompactProseConfiguration(
            text: prose,
            fontName: uiFont.fontName,
            fontSize: uiFont.pointSize,
            lineSpacing: lineSpacing,
            displayScale: UIScreen.main.scale
        )
    }

    private var compactProseForWidthMeasurement: String? {
        if !rendersMarkdown { return text }

        guard blocks.count == 1,
              case let .text(value) = blocks[0].kind else {
            return nil
        }

        // The simple prose path is rendered with one SwiftUI Text. Structured
        // Markdown keeps the established maximum-width fallback because lists,
        // tables, code, and inline presentation can legitimately need it.
        let inlineMarkdownMarkers = CharacterSet(charactersIn: "*_[]<>")
        guard value.rangeOfCharacter(from: inlineMarkdownMarkers) == nil else {
            return nil
        }
        // One unmatched backtick is commonly used as the closing eye/accent in
        // kaomoji such as `(´▽`)`. It cannot form an inline Markdown code span,
        // so keep treating that message as plain prose. Two or more backticks
        // remain on the established structured-Markdown fallback path.
        guard value.reduce(into: 0, { count, character in
            if character == "`" { count += 1 }
        }) < 2 else {
            return nil
        }
        return value
    }

    var body: some View {
        let renderedBlocks = rendersMarkdown ? blocks : []
        let selectionRoute = nativeSelectionRoute(in: renderedBlocks)
        Group {
            if selectionRoute == .unified {
                let settledPreparationSource: String? = !isStreaming && text.utf16.count >= 2_048 ? text : nil
                UnifiedSelectableProseText(
                    makeAttributedText: {
                        unifiedAttributedText(blocks: renderedBlocks)
                    },
                    renderSignature: "\(isStreaming)|\(text.hashValue)|\(fitsSingleLineBubble)|\(MarkdownReadingRhythm.layoutSignature)|\(fontSize)|\(lineSpacing)|\(resolvedListItemSpacing)|\(resolvedBlockSpacingScale)|\(rendersMarkdown)|\(fontName ?? "system")|\(String(describing: foregroundColor))|\(String(describing: largeHeadingColor))|\(String(describing: smallHeadingColor))|\(String(describing: resolvedLinkColor))|\(citationRenderSignature)|\(assistantColors?.hashValue ?? 0)",
                    linkColor: UIColor(resolvedLinkColor),
                    selectionTintColor: UIColor(selectionTintColor),
                    widthPolicy: resolvedCompactMaximumWidth.map { .fit(maxWidth: $0) } ?? .fill,
                    allowsSelection: allowsTextSelection && !isStreaming,
                    fitsSingleLineBubble: fitsSingleLineBubble,
                    preparesDisclosureContent: preparesDisclosureContent,
                    reasoningInk: reasoningInk(),
                    usesSharedMeasurementCache: !isStreaming,
                    updatesProseTail: isStreaming && !isUserMessage && !isReasoningText && citationSources.isEmpty,
                    preparationSource: settledPreparationSource,
                    shortQuotePreparationSource: shortQuotePreparationSource(
                        renderedBlocks, existingPreparationSource: settledPreparationSource
                    ),
                    onBlankLongPress: onBlankLongPress,
                    versionFlashContext: versionFlashContext,
                    versionFlashSegmentIndex: versionFlashSegmentIndex,
                    onOpenURL: { url in openURL(url) }
                )
                // Keep the native host for ordinary long replies. Completion still
                // clears local sizes and verifies the final text before reusing layout.
                .id(isStreaming || canFinishInPlace(renderedBlocks))
                .conditionalFillWidth(fillsAvailableWidth && !fitsSingleLineBubble && resolvedCompactMaximumWidth == nil)
            } else if selectionRoute == .mixed {
                mixedContent(blocks: renderedBlocks)
                    .messageTextWidthLayout(
                        fillsAvailableWidth: fillsAvailableWidth,
                        compactMaximumWidth: resolvedCompactMaximumWidth,
                        compactProseConfiguration: compactProseWidthConfiguration
                    )
            } else {
                legacyContent(blocks: renderedBlocks)
                    .messageTextWidthLayout(
                        fillsAvailableWidth: fillsAvailableWidth,
                        compactMaximumWidth: resolvedCompactMaximumWidth,
                        compactProseConfiguration: compactProseWidthConfiguration
                    )
            }
        }
        .task(id: citationSources.map(\.id).joined(separator: "|")) {
            await loadCitationFavicons()
        }
    }

    private func canFinishInPlace(_ blocks: [MarkdownRenderBlock]) -> Bool {
        // Preserve the clean TextKit host for mixed, interactive and custom-font content.
        guard !isUserMessage, !isReasoningText, !fitsSingleLineBubble, fontName == nil,
              citationSources.isEmpty, text.utf16.count >= 1_024,
              text.rangeOfCharacter(from: CharacterSet(charactersIn: "[<$\\")) == nil else {
            return false
        }
        return !blocks.contains { block in
            if case .horizontalRule = block.kind { return true }
            return false
        }
    }

    private func shortQuotePreparationSource(
        _ blocks: [MarkdownRenderBlock], existingPreparationSource: String?
    ) -> String? {
        guard !isStreaming, existingPreparationSource == nil, citationSources.isEmpty,
              blocks.contains(where: { $0.layout.quoteDepth > 0 }) else {
            return nil
        }
        return text
    }

    private func mixedProsePreparationSource(_ blocks: [MarkdownRenderBlock]) -> String? {
        guard !isStreaming, text.utf16.count >= 2_048 else { return nil }
        var weight = 0
        for block in blocks {
            switch block.kind {
            case let .text(value), let .heading(_, value):
                weight += value.utf16.count
            case let .list(entries):
                for entry in entries {
                    weight += entry.marker.utf16.count + entry.content.utf16.count
                }
            case .horizontalRule, .code, .table:
                break
            }
            if weight >= 2_048 { return text }
        }
        return nil
    }

    private func mixedContent(blocks: [MarkdownRenderBlock]) -> some View {
        VStack(alignment: .leading, spacing: resolvedBlockStackSpacing) {
            ForEach(mixedSegments(from: blocks)) { segment in
                switch segment.kind {
                case let .prose(proseBlocks):
                    UnifiedSelectableProseText(
                        makeAttributedText: {
                            UnifiedSelectableProseBuilder.makeAttributedText(
                                blocks: proseBlocks,
                                fontSize: fontSize,
                                lineSpacing: lineSpacing,
                                listItemSpacing: resolvedListItemSpacing,
                                blockSpacingScale: resolvedBlockSpacingScale,
                                textColor: UIColor(foregroundColor),
                                largeHeadingColor: largeHeadingColor.map { UIColor($0) },
                                smallHeadingColor: smallHeadingColor.map { UIColor($0) },
                                fontName: fontName,
                                citationSources: displayCitationSources,
                                citationFavicons: citationFavicons,
                                assistantColors: assistantColors
                            )
                        },
                        renderSignature: "mixed|\(MarkdownReadingRhythm.layoutSignature)|\(segment.id)|\(proseBlocks.hashValue)|\(fontSize)|\(lineSpacing)|\(resolvedListItemSpacing)|\(resolvedBlockSpacingScale)|\(fontName ?? "system")|\(String(describing: foregroundColor))|\(String(describing: largeHeadingColor))|\(String(describing: smallHeadingColor))|\(String(describing: resolvedLinkColor))|\(citationRenderSignature)|\(assistantColors?.hashValue ?? 0)",
                        linkColor: UIColor(resolvedLinkColor),
                        selectionTintColor: UIColor(selectionTintColor),
                        widthPolicy: resolvedCompactMaximumWidth.map { .fit(maxWidth: $0) } ?? .fill,
                        allowsSelection: allowsTextSelection && !isStreaming,
                        preparesDisclosureContent: preparesDisclosureContent,
                        reasoningInk: reasoningInk(mixedSegmentID: segment.id),
                        usesSharedMeasurementCache: !isStreaming,
                        preparationSource: nil,
                        cacheOnlyPreparationSource: mixedProsePreparationSource(proseBlocks),
                        onBlankLongPress: onBlankLongPress,
                        versionFlashContext: versionFlashContext,
                        versionFlashSegmentIndex: versionFlashSegmentIndex,
                        onOpenURL: { url in openURL(url) }
                    )
                    .id(nativeTextLayoutPhaseID)
                    .conditionalFillWidth(fillsAvailableWidth && resolvedCompactMaximumWidth == nil)

                case let .code(language, code, isClosed):
                    MarkdownCodeBlock(
                        blockID: segment.id,
                        language: language,
                        code: code,
                        isStreaming: isStreaming && !isClosed,
                        fontSize: max(11, fontSize - 4),
                        htmlRunnerEnabled: htmlRunnerEnabled,
                        htmlRunnerAllowCurrentChat: htmlRunnerAllowCurrentChat,
                        htmlRunnerConversationID: htmlRunnerConversationID,
                        autoCollapse: autoCollapseCodeBlock,
                        collapsedLineLimit: collapsedCodeLineLimit,
                        appearance: codeBlockAppearance,
                        allowsTextSelection: allowsTextSelection && !isStreaming,
                        contentMutationContext: contentMutationContext
                    )
                    .modifier(containerStyle(segment.layout))

                case let .table(table):
                    MarkdownTableBlock(
                        table: table,
                        assistantColors: assistantColors,
                        fontSize: fontSize,
                        lineSpacing: lineSpacing,
                        allowsTextSelection: allowsTextSelection && !isStreaming,
                        fontName: fontName,
                        usesCache: !isStreaming
                    )
                    .modifier(containerStyle(segment.layout))
                }
            }
        }
    }

    private func containerStyle(_ layout: MarkdownBlockLayout) -> MarkdownContainerStyle {
        MarkdownContainerStyle(layout: layout, fontSize: fontSize, fontName: fontName)
    }

    @ViewBuilder
    private func legacyContent(blocks: [MarkdownRenderBlock]) -> some View {
        if rendersMarkdown {
            VStack(alignment: .leading, spacing: resolvedBlockStackSpacing) {
                ForEach(blocks) { block in
                    Group {
                        switch block.kind {
                        case let .text(value):
                            if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                MarkdownTextBlock(
                                    text: value,
                                    fontSize: fontSize,
                                    lineSpacing: lineSpacing,
                                    isUserMessage: isUserMessage,
                                    allowsTextSelection: allowsLegacyTextSelection,
                                    foregroundColor: foregroundColor,
                                    fontName: fontName,
                                    usesCache: !isStreaming
                                )
                            }
                        case let .heading(level, value):
                            MarkdownHeadingBlock(
                                level: level,
                                text: value,
                                fontSize: fontSize,
                                lineSpacing: lineSpacing,
                                isUserMessage: isUserMessage,
                                allowsTextSelection: allowsLegacyTextSelection,
                                foregroundColor: resolvedHeadingColor(level: level),
                                fontName: fontName,
                                usesCache: !isStreaming
                            )
                        case let .list(entries):
                            MarkdownListBlock(
                                entries: entries,
                                fontSize: fontSize,
                                lineSpacing: lineSpacing,
                                isUserMessage: isUserMessage,
                                allowsTextSelection: allowsLegacyTextSelection,
                                foregroundColor: foregroundColor,
                                fontName: fontName,
                                usesCache: !isStreaming
                            )
                        case .horizontalRule:
                            MarkdownHorizontalRule()
                        case let .code(language, code, isClosed):
                            MarkdownCodeBlock(
                                blockID: block.id,
                                language: language,
                                code: code,
                                isStreaming: isStreaming && !isClosed,
                                fontSize: max(11, fontSize - 4),
                                htmlRunnerEnabled: htmlRunnerEnabled,
                                htmlRunnerAllowCurrentChat: htmlRunnerAllowCurrentChat,
                                htmlRunnerConversationID: htmlRunnerConversationID,
                                autoCollapse: autoCollapseCodeBlock,
                                collapsedLineLimit: collapsedCodeLineLimit,
                                appearance: codeBlockAppearance,
                                allowsTextSelection: allowsLegacyTextSelection,
                                contentMutationContext: contentMutationContext
                            )
                        case let .table(table):
                            MarkdownTableBlock(
                                table: table,
                                assistantColors: assistantColors,
                                fontSize: fontSize,
                                lineSpacing: lineSpacing,
                                allowsTextSelection: allowsTextSelection && !isStreaming,
                                fontName: fontName,
                                usesCache: !isStreaming
                            )
                        }
                    }
                    .modifier(containerStyle(block.layout))
                }
            }
        } else {
            Text(text)
                .font(
                    AppFontStore.swiftUIFont(
                        postScriptName: fontName,
                        size: fontSize,
                        fixedCustomSize: isUserMessage
                    )
                )
                .lineSpacing(lineSpacing)
                .foregroundStyle(foregroundColor)
                .controlledTextSelection(allowsTextSelection)
        }
    }

    private func unifiedAttributedText(
        blocks: [MarkdownRenderBlock]
    ) -> NSAttributedString {
        let sourceWeight = text.utf16.count
        let attributedText: NSAttributedString
        if sourceWeight >= 2_048, sourceWeight <= 32_768, citationSources.isEmpty {
            attributedText = CompletionProsePreparationCache.shared.text(
                for: .init(blocks: blocks, plainText: rendersMarkdown ? nil : text, assistantColors: assistantColors,
                           fontSize: fontSize, lineSpacing: lineSpacing,
                           listItemSpacing: resolvedListItemSpacing,
                           blockSpacingScale: resolvedBlockSpacingScale,
                           textColor: UIColor(foregroundColor),
                           largeHeadingColor: largeHeadingColor.map { UIColor($0) },
                           smallHeadingColor: smallHeadingColor.map { UIColor($0) },
                           fontName: fontName),
                sourceWeight: sourceWeight,
                make: { makeUnifiedAttributedText(blocks: blocks) }
            )
        } else {
            attributedText = makeUnifiedAttributedText(blocks: blocks)
        }
        return applyingStreamingTailFade(to: attributedText)
    }

    private func makeUnifiedAttributedText(
        blocks: [MarkdownRenderBlock]
    ) -> NSAttributedString {
        let attributedText: NSAttributedString
        if rendersMarkdown {
            attributedText = UnifiedSelectableProseBuilder.makeAttributedText(
                blocks: blocks,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                listItemSpacing: resolvedListItemSpacing,
                blockSpacingScale: resolvedBlockSpacingScale,
                textColor: UIColor(foregroundColor),
                largeHeadingColor: largeHeadingColor.map { UIColor($0) },
                smallHeadingColor: smallHeadingColor.map { UIColor($0) },
                fontName: fontName,
                citationSources: displayCitationSources,
                citationFavicons: citationFavicons,
                assistantColors: assistantColors
            )
        } else {
            attributedText = UnifiedSelectableProseBuilder.makePlainText(
                text,
                fontSize: fontSize,
                lineSpacing: lineSpacing,
                textColor: UIColor(foregroundColor),
                fontName: fontName
            )
        }
        return attributedText
    }

    private func applyingStreamingTailFade(
        to attributedText: NSAttributedString
    ) -> NSAttributedString {
        guard isStreaming,
              !isReasoningText,
              !isUserMessage,
              !reduceMotion,
              attributedText.length > 0 else {
            return attributedText
        }

        // ChatGPT-style streaming reveal: the newest rendered characters are
        // faint, then become solid as subsequent display batches move them out
        // of this tail window. Reuse the existing stream publication cadence;
        // no timer, task, scroll writer, or additional view identity is needed.
        let renderedString = attributedText.string
        // Keep the reveal compact and readable when the provider pauses between
        // tokens. A short, brighter tail preserves the soft entrance without
        // leaving a whole phrase looking stalled at very low opacity.
        // The reveal never needs more than eight composed characters. Looking
        // at the first sixteen preserves the exact old count while avoiding a
        // full grapheme traversal for every long streaming revision.
        let boundedCharacterCount = renderedString.prefix(16).count
        let fadeCharacterCount = min(8, max(1, boundedCharacterCount / 2))
        // Fresh builders may relinquish mutable strings. Cached preparation is
        // immutable, so its tail fade is applied to a private copy instead.
        let mutable = (attributedText as? NSMutableAttributedString)
            ?? NSMutableAttributedString(attributedString: attributedText)
        var tailRanges: [NSRange] = []
        tailRanges.reserveCapacity(fadeCharacterCount)

        renderedString.enumerateSubstrings(
            in: renderedString.startIndex..<renderedString.endIndex,
            options: [.byComposedCharacterSequences, .reverse]
        ) { substring, substringRange, _, stop in
            guard let substring,
                  !substring.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return
            }
            let range = NSRange(substringRange, in: renderedString)
            guard range.location < mutable.length,
                  mutable.attribute(
                    .attachment,
                    at: range.location,
                    effectiveRange: nil
                  ) == nil else {
                return
            }
            tailRanges.append(range)
            if tailRanges.count == fadeCharacterCount {
                stop = true
            }
        }

        tailRanges.reverse()
        let count = max(1, tailRanges.count)
        for (index, range) in tailRanges.enumerated() {
            let progress = Double(index + 1) / Double(count)
            let opacity = StreamingInk.opacity(at: progress)
            let baseColor = mutable.attribute(
                .foregroundColor,
                at: range.location,
                effectiveRange: nil
            ) as? UIColor ?? UIColor(foregroundColor)
            mutable.addAttribute(
                .foregroundColor,
                value: baseColor.withAlphaComponent(
                    baseColor.cgColor.alpha * CGFloat(opacity)
                ),
                range: range
            )
        }
        return mutable
    }

    private func reasoningInk(mixedSegmentID: Int? = nil) -> ReasoningInkUpdate? {
        guard isStreaming, !reduceMotion, let arrival = reasoningArrival else { return nil }
        return ReasoningInkUpdate(receivedAt: arrival.receivedAt) {
            // A newly mounted TextKit host has no last render. Recover the visible
            // prefix from the preceding source so reopening or changing Markdown
            // render routes does not replay the entire accumulated segment.
            guard arrival.previousSourceLength > 0 else { return "" }
            let source = text as NSString
            let prefix = source.substring(to: min(source.length, arrival.previousSourceLength))
            guard rendersMarkdown else { return prefix }
            let previousBlocks = blocks(for: prefix)
            if let mixedSegmentID {
                guard let segment = mixedSegments(from: previousBlocks).first(where: { $0.id == mixedSegmentID }),
                      case let .prose(prose) = segment.kind else { return "" }
                return makeUnifiedAttributedText(blocks: prose).string
            }
            return makeUnifiedAttributedText(blocks: previousBlocks).string
        }
    }

    private var resolvedLinkColor: Color {
        linkColor ?? (isUserMessage ? foregroundColor : Color(uiColor: .link))
    }

    private func resolvedHeadingColor(level: Int) -> Color {
        (level <= 2 ? largeHeadingColor : smallHeadingColor) ?? foregroundColor
    }

    private func nativeSelectionRoute(
        in blocks: [MarkdownRenderBlock]
    ) -> NativeSelectionRoute {
        guard prefersUnifiedNativeSelection || (rendersMarkdown && MarkdownMathSyntax.containsClosedMath(text)),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .legacy
        }
        guard rendersMarkdown else { return .unified }
        guard !blocks.isEmpty else { return .legacy }
        let containsMixedContent = blocks.contains { block in
            switch block.kind {
            case .code, .table:
                return true
            case .text, .heading, .list, .horizontalRule:
                return false
            }
        }
        return containsMixedContent ? .mixed : .unified
    }

    private func mixedSegments(
        from blocks: [MarkdownRenderBlock]
    ) -> [MixedMarkdownSegment] {
        var segments: [MixedMarkdownSegment] = []
        var pendingProse: [MarkdownRenderBlock] = []

        func flushProse() {
            guard let first = pendingProse.first else { return }
            segments.append(
                MixedMarkdownSegment(
                    id: first.id,
                    kind: .prose(pendingProse)
                )
            )
            pendingProse.removeAll(keepingCapacity: true)
        }

        for block in blocks {
            switch block.kind {
            case let .code(language, code, isClosed):
                flushProse()
                segments.append(
                    MixedMarkdownSegment(
                        id: block.id,
                        kind: .code(language: language, code: code, isClosed: isClosed),
                        layout: block.layout
                    )
                )

            case let .table(table):
                flushProse()
                segments.append(
                    MixedMarkdownSegment(
                        id: block.id,
                        kind: .table(table),
                        layout: block.layout
                    )
                )

            default:
                pendingProse.append(block)
            }
        }
        flushProse()
        return segments
    }

    private var allowsLegacyTextSelection: Bool {
        allowsTextSelection && !(prefersUnifiedNativeSelection && rendersMarkdown)
    }

    @MainActor
    private func loadCitationFavicons() async {
        var loadedFavicons = citationFavicons
        var didLoadNewFavicon = false
        // Provider results can include pages the user never opened or cited.
        for source in citationSources where source.nativeReferenceIDs == nil {
            let key = source.faviconKey
            guard !key.isEmpty, loadedFavicons[key] == nil else { continue }
            guard let image = await CitationFaviconLoader.shared.image(for: source.url) else { continue }
            loadedFavicons[key] = image
            didLoadNewFavicon = true
        }
        if didLoadNewFavicon {
            // Commit all newly available icons together. Updating @State once
            // prevents one full text remeasurement per citation during a
            // conversation switch while keeping the final attributed text
            // identical.
            citationFavicons = loadedFavicons
        }
    }
}

private struct MixedMarkdownSegment: Identifiable {
    enum Kind {
        case prose([MarkdownRenderBlock])
        case code(language: String, code: String, isClosed: Bool)
        case table(MarkdownTableContent)
    }

    let id: Int
    let kind: Kind
    var layout = MarkdownBlockLayout()
}

private extension View {
    @ViewBuilder
    func conditionalFillWidth(_ enabled: Bool) -> some View {
        if enabled {
            frame(maxWidth: .infinity, alignment: .leading)
        } else {
            self
        }
    }

    @ViewBuilder
    func messageTextWidthLayout(
        fillsAvailableWidth: Bool,
        compactMaximumWidth: CGFloat?,
        compactProseConfiguration: UserMessageCompactProseConfiguration? = nil
    ) -> some View {
        if let compactMaximumWidth {
            if let compactProseConfiguration {
                UserMessageCompactProseLayout(
                    maximumWidth: compactMaximumWidth,
                    configuration: compactProseConfiguration
                ) {
                    self
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    self.fixedSize(horizontal: true, vertical: false)
                    self.frame(maxWidth: compactMaximumWidth, alignment: .leading)
                }
            }
        } else if fillsAvailableWidth {
            frame(maxWidth: .infinity, alignment: .leading)
        } else {
            self
        }
    }

    @ViewBuilder
    func controlledTextSelection(_ enabled: Bool) -> some View {
        if enabled {
            textSelection(.enabled)
        } else {
            self
        }
    }

    @ViewBuilder
    func tableCellActions(_ text: String, enabled: Bool) -> some View {
        if enabled {
            contextMenu {
                Button {
                    UIPasteboard.general.string = text
                } label: {
                    Label(L10n.lookup("复制这一格"), systemImage: "doc.on.doc")
                }

                ShareLink(item: text) {
                    Label(L10n.lookup("分享这一格"), systemImage: "square.and.arrow.up")
                }
            }
        } else {
            self
        }
    }
}

private struct UserMessageCompactProseConfiguration {
    let text: String
    let fontName: String
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let displayScale: CGFloat

    var signature: String {
        "\(fontName)|\(fontSize)|\(lineSpacing)|\(displayScale)|\(text)"
    }
}

private struct UserMessageCompactProseLayout: Layout {
    struct Cache {
        var signature = ""
        var availableWidth: CGFloat = -1
        var childWidth: CGFloat = 0
        var measuredSize: CGSize = .zero
    }

    let maximumWidth: CGFloat
    let configuration: UserMessageCompactProseConfiguration

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) -> CGSize {
        guard let subview = subviews.first else { return .zero }

        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let availableWidth = max(1, min(maximumWidth, proposedWidth ?? maximumWidth))
        let signature = "\(configuration.signature)|\(maximumWidth)"
        if cache.signature == signature,
           abs(cache.availableWidth - availableWidth) < 0.001 {
            return cache.measuredSize
        }

        let displayScale = max(1, configuration.displayScale)
        let pixel = 1 / displayScale
        let naturalSize = subview.sizeThatFits(.unspecified)

        let childWidth: CGFloat
        let measuredSize: CGSize
        if naturalSize.width <= availableWidth + pixel {
            childWidth = min(availableWidth, naturalSize.width)
            measuredSize = naturalSize
        } else {
            let maximumSize = subview.sizeThatFits(
                ProposedViewSize(width: availableWidth, height: nil)
            )
            let candidateWidth = min(
                availableWidth,
                max(pixel, ceil(maximumSize.width / pixel) * pixel)
            )
            let candidateSize = subview.sizeThatFits(
                ProposedViewSize(width: candidateWidth, height: nil)
            )
            let preservesHeight = abs(candidateSize.height - maximumSize.height) <= pixel
            if candidateWidth < availableWidth - pixel, preservesHeight {
                childWidth = candidateWidth
                measuredSize = CGSize(width: candidateWidth, height: candidateSize.height)
            } else {
                childWidth = availableWidth
                measuredSize = CGSize(width: availableWidth, height: maximumSize.height)
            }
        }

        cache.signature = signature
        cache.availableWidth = availableWidth
        cache.childWidth = childWidth
        cache.measuredSize = measuredSize
        return measuredSize
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout Cache
    ) {
        guard let subview = subviews.first else { return }
        subview.place(
            at: bounds.origin,
            anchor: .topLeading,
            proposal: ProposedViewSize(width: cache.childWidth, height: nil)
        )
    }

}

private enum UnifiedTextWidthPolicy {
    case fill
    case fit(maxWidth: CGFloat)
}

#if PROSE_MEASUREMENT_REUSE_CANDIDATE
@MainActor
private final class StreamingProseMeasurement {
    @MainActor
    private final class Layout {
        let storage: NSTextStorage
        let manager = NSLayoutManager()
        let container: NSTextContainer

        init(text: NSAttributedString, width: CGFloat) {
            StreamLayoutWorkProbe.hit("text.measure.stackCreated")
            // Preserve the original construction order. Editing an attached empty
            // storage can fix font attributes differently from this fresh stack.
            storage = NSTextStorage(attributedString: text)
            container = NSTextContainer(size: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
            manager.allowsNonContiguousLayout = false
            container.lineFragmentPadding = 0
            container.lineBreakMode = .byWordWrapping
            container.widthTracksTextView = false
            storage.addLayoutManager(manager)
            manager.addTextContainer(container)
        }
    }

    private var layout: Layout?

    func usedRect(for text: NSAttributedString, width: CGFloat) -> CGRect {
        if let layout, layout.container.size.width == width,
           text.length > layout.storage.length,
           text.attributedSubstring(from: NSRange(location: 0, length: layout.storage.length)).isEqual(to: layout.storage) {
            let length = layout.storage.length
            StreamLayoutWorkProbe.hit("text.measure.prefixAppend")
            layout.storage.append(text.attributedSubstring(from: NSRange(location: length, length: text.length - length)))
            // NSTextStorage may normalize fallback fonts during an edit. Reuse
            // only when the edit leaves the exact requested attributes intact.
            if layout.storage.isEqual(to: text) {
                layout.manager.ensureLayout(for: layout.container)
                return layout.manager.usedRect(for: layout.container)
            }
        }
        if let layout, layout.container.size.width == width,
           layout.storage.length > 32, text.length >= layout.storage.length {
            let previousLength = layout.storage.length
            let candidateEnd = previousLength - 32
            let boundary = (layout.storage.string as NSString)
                .rangeOfComposedCharacterSequence(at: candidateEnd).location
            let newBoundary = (text.string as NSString)
                .rangeOfComposedCharacterSequence(at: candidateEnd).location
            let prefix = NSRange(location: 0, length: boundary)
            if boundary == newBoundary, boundary > 0,
               layout.storage.attributedSubstring(from: prefix)
                    .isEqual(to: text.attributedSubstring(from: prefix)) {
                let oldTail = NSRange(location: boundary, length: previousLength - boundary)
                let newTail = NSRange(location: boundary, length: text.length - boundary)
                layout.storage.replaceCharacters(in: oldTail, with: text.attributedSubstring(from: newTail))
                if layout.storage.isEqual(to: text) {
                    StreamLayoutWorkProbe.hit("text.measure.exactTailReplace")
                    layout.manager.ensureLayout(for: layout.container)
                    return layout.manager.usedRect(for: layout.container)
                }
            }
        }

        StreamLayoutWorkProbe.hit("text.measure.fullReplace")
        let fresh = Layout(text: text, width: width)
        layout = fresh
        fresh.manager.ensureLayout(for: fresh.container)
        return fresh.manager.usedRect(for: fresh.container)
    }
}
#endif

private enum StreamingInk {
    static func opacity(at position: Double) -> Double { 1 - 0.56 * pow(position, 1.2) }

    static let maximumDuration: TimeInterval = 0.26

    static func duration(forLineWidths lines: CGFloat) -> TimeInterval {
        let mix = min(1, max(0, (Double(lines) - 0.3) / 1.7))
        return 0.12 + (maximumDuration - 0.12) * mix * mix * (3 - 2 * mix)
    }
}

private struct ReasoningInkUpdate {
    let receivedAt: TimeInterval
    let previousRenderedText: () -> String
}

private struct UnifiedSelectableProseText: UIViewRepresentable {
    let makeAttributedText: () -> NSAttributedString
    let renderSignature: String
    let linkColor: UIColor
    let selectionTintColor: UIColor
    let widthPolicy: UnifiedTextWidthPolicy
    let allowsSelection: Bool
    var fitsSingleLineBubble = false
    var preparesDisclosureContent = false
    var reasoningInk: ReasoningInkUpdate?
    let usesSharedMeasurementCache: Bool
    var updatesProseTail = false
    let preparationSource: String?
    // Mixed prose reuses immutable preparation without changing its initial
    // content-deferral or link-style timing.
    var cacheOnlyPreparationSource: String? = nil
    // This channel only reuses preparation; it never enables initial deferral.
    var shortQuotePreparationSource: String? = nil
    let onBlankLongPress: ((CGPoint) -> Void)?
    let versionFlashContext: VersionFlashTextContext?
    let versionFlashSegmentIndex: Int?
    let onOpenURL: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UIView {
        let textView = GlyphSelectableTextView()
        textView.preparesDisclosureContent = preparesDisclosureContent
        textView.usesVisibleGlyphHitTesting = usesCompactBubbleHitTesting
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.contentInset = .zero
        textView.contentInsetAdjustmentBehavior = .never
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.lineBreakMode = .byWordWrapping
        textView.textContainer.widthTracksTextView = true
        textView.adjustsFontForContentSizeCategory = false
        textView.dataDetectorTypes = []
        textView.layoutManager.allowsNonContiguousLayout = false
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentCompressionResistancePriority(.required, for: .vertical)
        textView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.required, for: .vertical)
        textView.tuneInitialSelectionLongPress(
            to: GlyphSelectableTextView.initialSelectionLongPressDuration
        )
        textView.delegate = context.coordinator
        context.coordinator.textView = textView
        configureVersionFlashTrace(
            for: textView,
            coordinator: context.coordinator
        )
        if let traceContext = versionFlashContext,
           let hostToken = context.coordinator.versionFlashHostToken {
            VersionFlashTrace.record(
                "TEXT_MAKE"
                    + " host=h\(hostToken)"
                    + " seg=\(versionFlashSegmentIndex.map { String($0) } ?? "nil")"
                    + " \(traceContext.traceSummary)"
            )
        }
        if skipsRetiredPreparation(context) { return textView }
        applyOrDeferInitialContent(to: textView, coordinator: context.coordinator)
        prepareCompactLayoutIfNeeded(
            for: textView,
            coordinator: context.coordinator
        )
        if usesCompactBubbleHitTesting {
            let host = CompactSelectableTextHostView(textView: textView)
            host.onBlankLongPress = onBlankLongPress
            return host
        }
        return textView
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let textView = selectableTextView(in: uiView) else { return }
        guard !skipsRetiredPreparation(context) else { return }
        textView.preparesDisclosureContent = preparesDisclosureContent
        context.coordinator.textView = textView
        textView.usesVisibleGlyphHitTesting = usesCompactBubbleHitTesting
        (uiView as? CompactSelectableTextHostView)?.onBlankLongPress = onBlankLongPress
        configureVersionFlashTrace(
            for: textView,
            coordinator: context.coordinator
        )
        applyOrDeferInitialContent(to: textView, coordinator: context.coordinator)
        prepareCompactLayoutIfNeeded(
            for: textView,
            coordinator: context.coordinator
        )
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: UIView,
        context: Context
    ) -> CGSize? {
        guard let textView = selectableTextView(in: uiView) else { return nil }
        guard !skipsRetiredPreparation(context) else { return nil }
        // A measured size is sufficient for an unattached duplicate host.
        // Real content is installed synchronously before the host is displayed.
        if canDeferInitialContent(in: textView, coordinator: context.coordinator),
           let width = proposal.width, width.isFinite, width > 0 {
            let displayScale = max(1, textView.traitCollection.displayScale)
            let pixelWidth = Int((width * displayScale).rounded())
            let key = "\(renderSignature)|width:\(pixelWidth)|scale:\(displayScale)"
            if let size = UnifiedTextMeasurementCache.shared.value(for: key) {
                return size
            }
        }
        apply(to: textView, coordinator: context.coordinator)
        let width: CGFloat
        switch widthPolicy {
        case .fill:
            guard let proposedWidth = proposal.width,
                  proposedWidth.isFinite,
                  proposedWidth > 0 else { return nil }
            width = max(1, proposedWidth)
        case let .fit(maximumWidth):
            let cap = max(1, maximumWidth)
            width = fittedWidth(
                for: textView,
                cap: cap,
                coordinator: context.coordinator
            )
        }

        return measuredLayoutSize(
            for: textView,
            width: width,
            coordinator: context.coordinator
        )
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        selectableTextView(in: uiView)?.materializeInitialContent = nil
        guard let textView = selectableTextView(in: uiView),
              let traceContext = textView.versionFlashContext,
              let hostToken = textView.versionFlashHostToken else { return }
        VersionFlashTrace.record(
            "TEXT_DISMANTLE"
                + " host=h\(hostToken)"
                + " gen=\(textView.versionFlashGeneration)"
                + " seg=\(textView.versionFlashSegmentIndex.map { String($0) } ?? "nil")"
                + " len=\(textView.versionFlashUTF16Length)"
                + " \(traceContext.traceSummary)"
        )
    }

    private static func selectableTextView(in uiView: UIView) -> GlyphSelectableTextView? {
        if let textView = uiView as? GlyphSelectableTextView {
            return textView
        }
        return (uiView as? CompactSelectableTextHostView)?.textView
    }

    private func selectableTextView(in uiView: UIView) -> GlyphSelectableTextView? {
        Self.selectableTextView(in: uiView)
    }

    // Only bypass first installation into a retired, full-width prose host.
    // Keep the real UITextView and leave its signature unset. A current host
    // can still install and measure it normally. Never cache an empty size.
    private func skipsRetiredPreparation(_ context: Context) -> Bool {
        guard context.coordinator.appliedSignature == nil, usesSharedMeasurementCache,
              case .fill = widthPolicy else { return false }
        return context.environment.nativeChatTextHost?.isRetired == true
    }

    private func canDeferInitialContent(in textView: GlyphSelectableTextView, coordinator: Coordinator) -> Bool {
        guard case .fill = widthPolicy else { return false }
        return preparationSource != nil && usesSharedMeasurementCache
            && coordinator.appliedSignature == nil && textView.window == nil
    }

    private func applyOrDeferInitialContent(to textView: GlyphSelectableTextView, coordinator: Coordinator) {
        guard canDeferInitialContent(in: textView, coordinator: coordinator) else {
            apply(to: textView, coordinator: coordinator)
            return
        }
        textView.materializeInitialContent = { view in
            apply(to: view, coordinator: coordinator)
            let width = view.bounds.width
            if width.isFinite, width > 0 {
                // Also resolve view-specific rule attachments at the real width.
                _ = measuredLayoutSize(for: view, width: width, coordinator: coordinator)
            }
        }
    }

    private func configureVersionFlashTrace(
        for textView: GlyphSelectableTextView,
        coordinator: Coordinator
    ) {
        guard VersionFlashTrace.isEnabled else { return }
        guard versionFlashContext != nil || coordinator.versionFlashContext != nil else {
            return
        }
        if coordinator.versionFlashHostToken == nil {
            coordinator.versionFlashHostToken = VersionFlashTrace.allocateHostToken()
        }
        textView.configureVersionFlashTrace(
            hostToken: coordinator.versionFlashHostToken,
            context: versionFlashContext,
            segmentIndex: versionFlashSegmentIndex,
            generation: coordinator.versionFlashGeneration,
            utf16Length: textView.textStorage.length
        )
    }

    private func prepareCompactLayoutIfNeeded(
        for textView: GlyphSelectableTextView,
        coordinator: Coordinator
    ) {
        guard case let .fit(maximumWidth) = widthPolicy else { return }
        let preparationSignature = "\(renderSignature)|fit:\(maximumWidth)"
        guard coordinator.preparedCompactLayoutSignature != preparationSignature else { return }
        let width = fittedWidth(
            for: textView,
            cap: max(1, maximumWidth),
            coordinator: coordinator
        )
        _ = measuredLayoutSize(
            for: textView,
            width: width,
            coordinator: coordinator
        )
        coordinator.preparedCompactLayoutSignature = preparationSignature
    }

    private var usesCompactBubbleHitTesting: Bool {
        switch widthPolicy {
        case .fill:
            return false
        case .fit:
            return true
        }
    }

    private func measuredLayoutSize(
        for textView: GlyphSelectableTextView,
        width: CGFloat,
        coordinator: Coordinator
    ) -> CGSize {
        StreamLayoutWorkProbe.hit("text.measure.request")
        #if PROSE_MEASUREMENT_REUSE_CANDIDATE
        defer { if usesSharedMeasurementCache { coordinator.streamingMeasurement = nil } }
        #endif
        updateHorizontalRuleAttachments(in: textView, attachments: coordinator.horizontalRuleAttachments, width: width)

        let displayScale = max(1, textView.traitCollection.displayScale)
        let pixelWidth = Int((width * displayScale).rounded())
        let cacheKey = "\(renderSignature)|width:\(pixelWidth)|scale:\(displayScale)"
        if let localSize = coordinator.measuredLayoutSizes[cacheKey] {
            StreamLayoutWorkProbe.hit("text.measure.localHit")
            return localSize
        }
        if usesSharedMeasurementCache,
           let sharedSize = UnifiedTextMeasurementCache.shared.value(for: cacheKey) {
            StreamLayoutWorkProbe.hit("text.measure.sharedHit")
            coordinator.measuredLayoutSizes[cacheKey] = sharedSize
            return sharedSize
        }

        // Measure on a detached TextKit stack. The represented UITextView belongs
        // to SwiftUI, so sizeThatFits must not mutate its bounds or force its
        // attached layout/drawing tree through a full-document pass.
        StreamLayoutWorkProbe.hit("text.measure.miss")
        // The final pass can use the detached layout once. It validates width
        // and attributed text, and never publishes that size to the shared cache.
        #if PROSE_MEASUREMENT_REUSE_CANDIDATE
        if (!usesSharedMeasurementCache || coordinator.streamingMeasurement != nil),
           !fitsSingleLineBubble, coordinator.horizontalRuleAttachments.isEmpty {
            let measurement = coordinator.streamingMeasurement ?? StreamingProseMeasurement()
            coordinator.streamingMeasurement = measurement
            let usedRect = measurement.usedRect(for: textView.attributedText, width: width)
            let measuredSize = CGSize(width: width, height: max(1, ceil(usedRect.maxY)) + 1 / displayScale)
            coordinator.measuredLayoutSizes[cacheKey] = measuredSize
            return measuredSize
        }
        #endif
        let measurementStorage = NSTextStorage(attributedString: textView.attributedText)
        let measurementLayoutManager = NSLayoutManager()
        measurementLayoutManager.allowsNonContiguousLayout = false
        let measurementContainer = NSTextContainer(size: CGSize(
            width: width,
            height: CGFloat.greatestFiniteMagnitude
        ))
        measurementContainer.lineFragmentPadding = 0
        measurementContainer.lineBreakMode = .byWordWrapping
        measurementContainer.widthTracksTextView = false
        measurementStorage.addLayoutManager(measurementLayoutManager)
        measurementLayoutManager.addTextContainer(measurementContainer)
        measurementLayoutManager.ensureLayout(for: measurementContainer)
        let usedRect = measurementLayoutManager.usedRect(for: measurementContainer)
        // SwiftUI can contract a represented view by one display pixel while
        // reconciling the surrounding stack. Keep that pixel outside TextKit's
        // measured bottom so the final line fragment is not clipped initially.
        let hostLayoutPixel = 1 / displayScale
        let height = max(1, ceil(usedRect.maxY)) + hostLayoutPixel
        var measuredSize = CGSize(width: width, height: height)
        // Reuse the height pass. Once text wraps, keep the proposed width and its line breaks.
        if fitsSingleLineBubble, coordinator.horizontalRuleAttachments.isEmpty,
           measurementLayoutManager.numberOfGlyphs > 0 {
            var firstLine = NSRange()
            _ = measurementLayoutManager.lineFragmentRect(forGlyphAt: 0, effectiveRange: &firstLine)
            if firstLine.length == measurementLayoutManager.numberOfGlyphs {
                measuredSize.width = min(width, naturalTextWidth(usedRect, scale: displayScale))
            }
        }
        coordinator.measuredLayoutSizes[cacheKey] = measuredSize
        if usesSharedMeasurementCache {
            UnifiedTextMeasurementCache.shared.insert(measuredSize, for: cacheKey)
        }

        return measuredSize
    }

    private func naturalTextWidth(_ usedRect: CGRect, scale: CGFloat) -> CGFloat {
        let pixel = 1 / scale
        return max(pixel, ceil(usedRect.maxX * scale) / scale + pixel)
    }

    private func fittedWidth(
        for textView: UITextView,
        cap: CGFloat,
        coordinator: Coordinator
    ) -> CGFloat {
        if !coordinator.horizontalRuleAttachments.isEmpty {
            return cap
        }
        if coordinator.naturalWidthSignature == renderSignature,
           let naturalWidth = coordinator.naturalTextWidth {
            return min(cap, naturalWidth)
        }

        let measurementWidth = max(4_096, cap)
        let measurementStorage = NSTextStorage(attributedString: textView.attributedText)
        let measurementLayoutManager = NSLayoutManager()
        measurementLayoutManager.allowsNonContiguousLayout = false
        let measurementContainer = NSTextContainer(size: CGSize(
            width: measurementWidth,
            height: CGFloat.greatestFiniteMagnitude
        ))
        measurementContainer.lineFragmentPadding = 0
        measurementContainer.lineBreakMode = .byWordWrapping
        measurementContainer.widthTracksTextView = false
        measurementStorage.addLayoutManager(measurementLayoutManager)
        measurementLayoutManager.addTextContainer(measurementContainer)
        measurementLayoutManager.ensureLayout(for: measurementContainer)
        let usedRect = measurementLayoutManager.usedRect(for: measurementContainer)
        let displayScale = max(1, textView.traitCollection.displayScale)
        let naturalWidth = naturalTextWidth(usedRect, scale: displayScale)
        coordinator.naturalWidthSignature = renderSignature
        coordinator.naturalTextWidth = naturalWidth
        return min(cap, naturalWidth)
    }

    private func horizontalRuleAttachments(in textView: UITextView) -> [HorizontalRuleTextAttachment] {
        let fullRange = NSRange(location: 0, length: textView.textStorage.length)
        var attachments: [HorizontalRuleTextAttachment] = []
        textView.textStorage.enumerateAttribute(.attachment, in: fullRange) { value, _, _ in
            if let attachment = value as? HorizontalRuleTextAttachment {
                attachments.append(attachment)
            }
        }
        return attachments
    }

    private func apply(to textView: GlyphSelectableTextView, coordinator: Coordinator) {
        StreamLayoutWorkProbe.hit("text.apply.request")
        textView.materializeInitialContent = nil
        textView.usesSettledDecorationCache = usesSharedMeasurementCache
        textView.isSelectable = allowsSelection
        textView.tintColor = selectionTintColor
        if reasoningInk == nil { textView.decorationLayoutManager.clearReasoningInk() }
        coordinator.onOpenURL = onOpenURL
        let signatureChanged = coordinator.appliedSignature != renderSignature
        let attributedText: NSAttributedString?
        if signatureChanged, let source = shortQuotePreparationSource {
            let traits = textView.traitCollection
            attributedText = SettledMarkdownPreparationCache.shared.shortQuote(
                for: .init(signature: renderSignature, source: source,
                           interfaceStyle: traits.userInterfaceStyle, contrast: traits.accessibilityContrast),
                make: makeAttributedText
            )
        } else if signatureChanged, let preparationSource = preparationSource ?? cacheOnlyPreparationSource {
            let traits = textView.traitCollection
            attributedText = SettledMarkdownPreparationCache.shared.prose(
                for: .init(signature: renderSignature, source: preparationSource,
                           interfaceStyle: traits.userInterfaceStyle, contrast: traits.accessibilityContrast),
                make: makeAttributedText
            )
        } else {
            attributedText = signatureChanged ? makeAttributedText() : nil
        }
        if VersionFlashTrace.isEnabled {
            prepareVersionFlashApply(
                to: textView,
                coordinator: coordinator,
                utf16Length: attributedText?.length ?? textView.textStorage.length
            )
        }
        guard let attributedText else { StreamLayoutWorkProbe.hit("text.apply.sameSignature"); return }
        StreamLayoutWorkProbe.hit("text.apply.changedSignature")
        // Configure links while the first settled long-prose view is empty.
        // Applying link attributes after filling it can lay out the text again.
        let preparesInitialLinkStyle = coordinator.appliedSignature == nil && preparationSource != nil
        let linkAttributes: [NSAttributedString.Key: Any] = [
            .foregroundColor: linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        if preparesInitialLinkStyle {
            textView.linkTextAttributes = linkAttributes
        }
        if let reasoningInk {
            let previous = coordinator.appliedSignature == nil ? nil : textView.textStorage.string
            textView.decorationLayoutManager.prepareReasoningInk(
                for: attributedText.string, previous: previous, update: reasoningInk
            )
        }
        coordinator.appliedSignature = renderSignature
        coordinator.naturalWidthSignature = nil
        coordinator.naturalTextWidth = nil
        coordinator.measuredLayoutSizes.removeAll(keepingCapacity: true)
        textView.installProse(attributedText, updatingTail: updatesProseTail)
        coordinator.horizontalRuleAttachments = horizontalRuleAttachments(in: textView)
        if !preparesInitialLinkStyle {
            textView.linkTextAttributes = linkAttributes
        }
        textView.contentDidChangeForViewportDrawing()
        if VersionFlashTrace.isEnabled {
            finishVersionFlashApply(
                coordinator: coordinator,
                utf16Length: attributedText.length
            )
        }
    }

    private func prepareVersionFlashApply(
        to textView: GlyphSelectableTextView,
        coordinator: Coordinator,
        utf16Length: Int
    ) {
        let previousContext = coordinator.versionFlashContext
        let previousSegmentIndex = coordinator.versionFlashSegmentIndex
        guard versionFlashContext != nil || previousContext != nil else { return }
        if coordinator.versionFlashHostToken == nil {
            coordinator.versionFlashHostToken = VersionFlashTrace.allocateHostToken()
        }
        let signatureChanged = coordinator.appliedSignature != renderSignature
        let contextChanged = previousContext != versionFlashContext
            || previousSegmentIndex != versionFlashSegmentIndex
        if signatureChanged || contextChanged {
            coordinator.versionFlashGeneration &+= 1
        }
        textView.configureVersionFlashTrace(
            hostToken: coordinator.versionFlashHostToken,
            context: versionFlashContext,
            segmentIndex: versionFlashSegmentIndex,
            generation: coordinator.versionFlashGeneration,
            utf16Length: utf16Length
        )
        guard !signatureChanged else { return }
        if contextChanged, let hostToken = coordinator.versionFlashHostToken {
            VersionFlashTrace.record(
                "TEXT_REBIND"
                    + " host=h\(hostToken)"
                    + " gen=\(coordinator.versionFlashGeneration)"
                    + " oldMsg=\(previousContext.map { VersionFlashTrace.identifierToken($0.messageID) } ?? "nil")"
                    + " oldSeg=\(previousSegmentIndex.map { String($0) } ?? "nil")"
                    + " msg=\(versionFlashContext.map { VersionFlashTrace.identifierToken($0.messageID) } ?? "nil")"
                    + " seg=\(versionFlashSegmentIndex.map { String($0) } ?? "nil")"
                    + " len=\(utf16Length)"
            )
        }
        coordinator.versionFlashContext = versionFlashContext
        coordinator.versionFlashSegmentIndex = versionFlashSegmentIndex
        coordinator.versionFlashAppliedLength = utf16Length
    }

    private func finishVersionFlashApply(
        coordinator: Coordinator,
        utf16Length: Int
    ) {
        let previousContext = coordinator.versionFlashContext
        let previousSegmentIndex = coordinator.versionFlashSegmentIndex
        let previousLength = coordinator.versionFlashAppliedLength
        if let hostToken = coordinator.versionFlashHostToken,
           let traceContext = versionFlashContext ?? previousContext {
            VersionFlashTrace.record(
                "TEXT_APPLY"
                    + " host=h\(hostToken)"
                    + " oldGen=\(max(0, coordinator.versionFlashGeneration - 1))"
                    + " gen=\(coordinator.versionFlashGeneration)"
                    + " oldMsg=\(previousContext.map { VersionFlashTrace.identifierToken($0.messageID) } ?? "nil")"
                    + " oldSeg=\(previousSegmentIndex.map { String($0) } ?? "nil")"
                    + " oldLen=\(previousLength.map { String($0) } ?? "nil")"
                    + " newLen=\(utf16Length)"
                    + " \(traceContext.traceSummary)"
                    + " seg=\(versionFlashSegmentIndex.map { String($0) } ?? "nil")"
            )
        }
        coordinator.versionFlashContext = versionFlashContext
        coordinator.versionFlashSegmentIndex = versionFlashSegmentIndex
        coordinator.versionFlashAppliedLength = utf16Length
    }

    private func updateHorizontalRuleAttachments(
        in textView: UITextView,
        attachments: [HorizontalRuleTextAttachment],
        width: CGFloat
    ) {
        guard !attachments.isEmpty else { return }
        let fullRange = NSRange(location: 0, length: textView.textStorage.length)
        let displayScale = max(1, textView.traitCollection.displayScale)
        let pixel = 1 / displayScale
        let ruleWidth = max(pixel, floor(width * displayScale) / displayScale - pixel)
        var changed = false
        for attachment in attachments {
            let targetBounds = CGRect(x: 0, y: 4, width: ruleWidth, height: 1)
            guard abs(attachment.bounds.width - targetBounds.width) > 0.5
                    || abs(attachment.bounds.origin.y - targetBounds.origin.y) > 0.5
                    || abs(attachment.bounds.height - targetBounds.height) > 0.5 else { continue }
            attachment.bounds = targetBounds
            changed = true
        }
        if changed {
            textView.layoutManager.invalidateLayout(
                forCharacterRange: fullRange,
                actualCharacterRange: nil
            )
            textView.layoutManager.invalidateDisplay(forCharacterRange: fullRange)
            textView.setNeedsDisplay()
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var versionFlashHostToken: Int?
        var versionFlashGeneration = 0
        var versionFlashContext: VersionFlashTextContext?
        var versionFlashSegmentIndex: Int?
        var versionFlashAppliedLength: Int?
        var appliedSignature: String?
        var naturalWidthSignature: String?
        var naturalTextWidth: CGFloat?
        var preparedCompactLayoutSignature: String?
        var measuredLayoutSizes: [String: CGSize] = [:]
        #if PROSE_MEASUREMENT_REUSE_CANDIDATE
        var streamingMeasurement: StreamingProseMeasurement?
        #endif
        // References belong to the currently installed text, even on a size-cache hit.
        var horizontalRuleAttachments: [HorizontalRuleTextAttachment] = []
        weak var textView: GlyphSelectableTextView?
        var onOpenURL: ((URL) -> Void)?

        func textViewDidEndEditing(_ textView: UITextView) {
            (textView as? GlyphSelectableTextView)?.clearSelection(resign: false)
        }

        func textView(
            _ textView: UITextView,
            shouldInteractWith URL: URL,
            in characterRange: NSRange,
            interaction: UITextItemInteraction
        ) -> Bool {
            onOpenURL?(URL)
            return false
        }

    }
}

private final class CompactSelectableTextHostView: UIView {
    let textView: GlyphSelectableTextView
    private let blankOverlay: SelectableTextBlankOverlayView

    var onBlankLongPress: ((CGPoint) -> Void)? {
        didSet {
            blankOverlay.onLongPress = onBlankLongPress
        }
    }

    init(textView: GlyphSelectableTextView) {
        self.textView = textView
        blankOverlay = SelectableTextBlankOverlayView(textView: textView)
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        addSubview(textView)
        addSubview(blankOverlay)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        textView.frame = bounds
        blankOverlay.frame = bounds
    }
}

private final class SelectableTextBlankOverlayView: UIView, UIGestureRecognizerDelegate {
    weak var textView: GlyphSelectableTextView?
    var onLongPress: ((CGPoint) -> Void)?

    init(textView: GlyphSelectableTextView) {
        self.textView = textView
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        isAccessibilityElement = false

        let recognizer = UILongPressGestureRecognizer(
            target: self,
            action: #selector(handleLongPress(_:))
        )
        recognizer.minimumPressDuration = 0.5
        recognizer.allowableMovement = 10
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = self
        addGestureRecognizer(recognizer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard onLongPress != nil,
              super.point(inside: point, with: event),
              let textView else { return false }
        return textView.isBlankReactionPoint(convert(point, to: textView))
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        onLongPress?(recognizer.location(in: window))
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

private final class MarkdownDecorationLayoutManager: NSLayoutManager {
    private struct InkBatch {
        let characters: NSRange
        let receivedAt: TimeInterval
        var startedAt: TimeInterval?
        var duration = StreamingInk.maximumDuration
    }

    private var inkBatches: [InkBatch] = []
    private var inkDisplayLink: CADisplayLink?

    func prepareReasoningInk(for text: String, previous: String?, update: ReasoningInkUpdate) {
        let now = CACurrentMediaTime()
        guard now - update.receivedAt <= StreamingInk.maximumDuration else {
            clearReasoningInk()
            return
        }
        let prefix = previous ?? update.previousRenderedText()
        let prefixLength = prefix.utf16.count
        let rendered = text as NSString
        guard prefixLength <= rendered.length,
              rendered.compare(prefix, options: .literal, range: NSRange(location: 0, length: prefixLength)) == .orderedSame else {
            // A Markdown rewrite can invalidate glyph positions from older batches.
            clearReasoningInk()
            return
        }
        guard rendered.length > prefixLength else { return }
        if inkDisplayLink == nil {
            inkBatches.removeAll { now - $0.receivedAt > StreamingInk.maximumDuration }
        }
        let suffix = NSRange(location: prefixLength, length: rendered.length - prefixLength)
        inkBatches.append(InkBatch(characters: suffix, receivedAt: update.receivedAt))
    }

    func clearReasoningInk() {
        guard !inkBatches.isEmpty else { return }
        let dirty = NSUnionRange(inkBatches[0].characters, inkBatches[inkBatches.count - 1].characters)
        inkBatches.removeAll(keepingCapacity: true)
        inkDisplayLink?.invalidate()
        inkDisplayLink = nil
        invalidateInk(in: dirty)
    }

    private func invalidateInk(in range: NSRange) {
        let dirty = NSIntersectionRange(range, NSRange(location: 0, length: textStorage?.length ?? 0))
        if dirty.length > 0 { invalidateDisplay(forCharacterRange: dirty) }
    }

    @objc private func advanceReasoningInk() {
        guard let first = inkBatches.first, let last = inkBatches.last else { return }
        let now = CACurrentMediaTime()
        let dirty = NSUnionRange(first.characters, last.characters)
        inkBatches.removeAll { now - ($0.startedAt ?? $0.receivedAt) >= $0.duration }
        if inkBatches.isEmpty {
            inkDisplayLink?.invalidate()
            inkDisplayLink = nil
        }
        // Only redraw glyphs. Markdown preparation, row size and the stored
        // attributed string do not change on an animation frame.
        invalidateInk(in: dirty)
    }

    private func inkDuration(for glyphs: NSRange) -> TimeInterval {
        guard let container = textContainers.first, container.size.width > 0 else {
            return StreamingInk.maximumDuration
        }
        let width = max(1, container.size.width - 2 * container.lineFragmentPadding)
        var lineWidths: CGFloat = 0
        enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, line, stop in
            let part = NSIntersectionRange(glyphs, line)
            let extent = part == line ? used.width : self.boundingRect(forGlyphRange: part, in: container).width
            lineWidths += min(1, extent / width)
            if lineWidths >= 2 { stop.pointee = true }
        }
        return StreamingInk.duration(forLineWidths: lineWidths)
    }

    private func drawReasoningInk(in visible: NSRange, at origin: CGPoint, context: CGContext) {
        let now = CACurrentMediaTime()
        var cursor = visible.location
        for index in inkBatches.indices {
            let characters = inkBatches[index].characters
            guard NSMaxRange(characters) <= (textStorage?.length ?? 0) else { continue }
            let glyphs = glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
            let part = NSIntersectionRange(visible, glyphs)
            guard part.length > 0, NSMaxRange(part) > cursor else { continue }
            if inkBatches[index].startedAt == nil {
                guard now - inkBatches[index].receivedAt <= StreamingInk.maximumDuration else { continue }
                let duration = inkDuration(for: glyphs)
                inkBatches[index].duration = duration
                inkBatches[index].startedAt = now
            }
            let batch = inkBatches[index]
            let elapsed = min(1, max(0, (now - (batch.startedAt ?? now)) / batch.duration))
            if elapsed >= 1 { continue }
            if inkDisplayLink == nil {
                let link = CADisplayLink(target: self, selector: #selector(advanceReasoningInk))
                link.add(to: .main, forMode: .common)
                inkDisplayLink = link
            }
            if cursor < part.location {
                super.drawGlyphs(forGlyphRange: NSRange(location: cursor, length: part.location - cursor), at: origin)
                cursor = part.location
            }
            // Reading-order bands share one clock, including across wrapped
            // lines. Drawing at glyph boundaries preserves composed characters.
            let bandWidth = max(1, (glyphs.length + 19) / 20)
            let remainingShade = (1 - elapsed) * (1 - elapsed)
            context.saveGState()
            while cursor < NSMaxRange(part) {
                let bandEnd = min(glyphs.length, ((cursor - glyphs.location) / bandWidth + 1) * bandWidth)
                let end = min(NSMaxRange(part), glyphs.location + bandEnd)
                let position = Double(bandEnd) / Double(glyphs.length)
                let opacity = 1 - remainingShade * (1 - StreamingInk.opacity(at: position))
                context.setAlpha(CGFloat(opacity))
                super.drawGlyphs(forGlyphRange: NSRange(location: cursor, length: end - cursor), at: origin)
                cursor = end
            }
            context.restoreGState()
        }
        if cursor < NSMaxRange(visible) {
            super.drawGlyphs(forGlyphRange: NSRange(location: cursor, length: NSMaxRange(visible) - cursor), at: origin)
        }
    }

    var usesDarkAppearance = false
    var permittedDrawingRect: CGRect?
    var usesSettledDecorationCache = false {
        didSet {
            if oldValue != usesSettledDecorationCache { clearDecorationCache() }
        }
    }
    private struct DecorationRanges {
        var quotes: [NSRange] = []
        var inlineCode: [NSRange] = []
    }
    private weak var decorationStorage: NSTextStorage?
    private var decorationRanges: DecorationRanges?
    private var attemptedDecorationCache = false
    // At most 2,048 ranges (32 KiB payload, plus array overhead). Very heavily
    // decorated text retains the bounded visible-range enumeration path.
    private static let maximumCachedDecorationRanges = 2_048
    var versionFlashHostToken: Int?
    var versionFlashContext: VersionFlashTextContext?
    var versionFlashSegmentIndex: Int?
    var versionFlashGeneration = 0
    var versionFlashUTF16Length = 0

    override func processEditing(
        for textStorage: NSTextStorage,
        edited editMask: NSTextStorage.EditActions,
        range newCharRange: NSRange,
        changeInLength delta: Int,
        invalidatedRange invalidatedCharRange: NSRange
    ) {
        clearDecorationCache()
        super.processEditing(for: textStorage, edited: editMask, range: newCharRange,
                             changeInLength: delta, invalidatedRange: invalidatedCharRange)
    }

    private func clearDecorationCache() {
        decorationStorage = nil
        decorationRanges = nil
        attemptedDecorationCache = false
    }

    private func settledDecorationRanges(in storage: NSTextStorage) -> DecorationRanges? {
        guard usesSettledDecorationCache else { return nil }
        if decorationStorage !== storage {
            clearDecorationCache()
            decorationStorage = storage
        }
        if attemptedDecorationCache { return decorationRanges }
        attemptedDecorationCache = true

        var result = DecorationRanges()
        var overflow = false
        for attribute in [NSAttributedString.Key.moccaQuoteBlock, .moccaInlineCode] {
            storage.enumerateAttribute(attribute, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
                guard self.isDecoration(value, for: attribute) else { return }
                guard result.quotes.count + result.inlineCode.count < Self.maximumCachedDecorationRanges else {
                    overflow = true
                    stop.pointee = true
                    return
                }
                if attribute == .moccaQuoteBlock { result.quotes.append(range) }
                else { result.inlineCode.append(range) }
            }
            if overflow { return nil }
        }
        decorationRanges = result
        return result
    }

    private func isDecoration(_ value: Any?, for attribute: NSAttributedString.Key) -> Bool {
        attribute == .moccaQuoteBlock ? value is String : (value as? Bool) == true
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        let visibleGlyphs = viewportLimitedGlyphRange(glyphsToShow)
        guard visibleGlyphs.length > 0 else { return }
        if !inkBatches.isEmpty, let context = UIGraphicsGetCurrentContext() {
            drawReasoningInk(in: visibleGlyphs, at: origin, context: context)
        } else {
            super.drawGlyphs(forGlyphRange: visibleGlyphs, at: origin)
        }
        if let traceContext = versionFlashContext,
           let hostToken = versionFlashHostToken {
            VersionFlashTrace.recordOnce(
                "textDraw-\(hostToken)-\(versionFlashGeneration)",
                "TEXT_DRAW"
                    + " host=h\(hostToken)"
                    + " gen=\(versionFlashGeneration)"
                    + " seg=\(versionFlashSegmentIndex.map { String($0) } ?? "nil")"
                    + " len=\(versionFlashUTF16Length)"
                    + " glyphStart=\(visibleGlyphs.location)"
                    + " glyphLen=\(visibleGlyphs.length)"
                    + " \(traceContext.traceSummary)"
            )
        }
    }

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        let visibleGlyphs = viewportLimitedGlyphRange(glyphsToShow)
        guard visibleGlyphs.length > 0 else { return }
        guard let context = UIGraphicsGetCurrentContext() else {
            super.drawBackground(forGlyphRange: visibleGlyphs, at: origin)
            return
        }
        let settledRanges = textStorage.flatMap { settledDecorationRanges(in: $0) }
        if settledRanges?.inlineCode.isEmpty != true || settledRanges?.quotes.isEmpty != true {
            context.saveGState()
            if settledRanges?.inlineCode.isEmpty != true {
                drawInlineCodeBackgrounds(forGlyphRange: visibleGlyphs, at: origin)
            }
            if settledRanges?.quotes.isEmpty != true {
                drawQuoteBars(forGlyphRange: visibleGlyphs, at: origin)
            }
            context.restoreGState()
        }
        super.drawBackground(forGlyphRange: visibleGlyphs, at: origin)
    }

    private func viewportLimitedGlyphRange(_ proposedRange: NSRange) -> NSRange {
        guard let viewportRect = permittedDrawingRect,
              let textContainer = textContainers.first else {
            return proposedRange
        }
        guard !viewportRect.isNull, !viewportRect.isEmpty else {
            return NSRange(location: proposedRange.location, length: 0)
        }

        let viewportGlyphs = glyphRange(
            forBoundingRect: viewportRect,
            in: textContainer
        )
        return NSIntersectionRange(proposedRange, viewportGlyphs)
    }

    private func enumerateVisibleDecoration(
        _ attribute: NSAttributedString.Key,
        forGlyphRange glyphsToShow: NSRange,
        using body: (NSRange) -> Void
    ) {
        guard let textStorage, textStorage.length > 0, glyphsToShow.length > 0 else { return }
        let cached = settledDecorationRanges(in: textStorage).map {
            attribute == .moccaQuoteBlock ? $0.quotes : $0.inlineCode
        }
        // Plain, settled text needs no repeated attribute search or conversion
        // from glyphs to characters, however long or short that text is.
        if cached?.isEmpty == true { return }
        let fullRange = NSRange(location: 0, length: textStorage.length)
        let visibleCharacters = NSIntersectionRange(
            characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil), fullRange
        )
        guard visibleCharacters.length > 0 else { return }

        if let cached {
            // Ranges were enumerated in text order and preserve full boundary
            // runs. Locate only the decorations intersecting this drawing pass.
            var lower = 0, upper = cached.count
            while lower < upper {
                let middle = (lower + upper) / 2
                if NSMaxRange(cached[middle]) <= visibleCharacters.location { lower = middle + 1 }
                else { upper = middle }
            }
            while lower < cached.count, cached[lower].location < NSMaxRange(visibleCharacters) {
                body(cached[lower])
                lower += 1
            }
            return
        }

        // Scrolling redraws a viewport-sized glyph range. Avoid scanning the
        // decorations in the rest of a long, unchanged reply on every redraw.
        textStorage.enumerateAttribute(attribute, in: visibleCharacters) { value, range, _ in
            guard self.isDecoration(value, for: attribute) else { return }
            var decorationRange = range
            if range.location == visibleCharacters.location
                || NSMaxRange(range) == NSMaxRange(visibleCharacters) {
                // Enumeration clips boundary runs. Recover their original
                // extent so quote bars and wrapped inline-code corners keep
                // exactly the same shape as the full-document drawing path.
                _ = textStorage.attribute(
                    attribute, at: range.location,
                    longestEffectiveRange: &decorationRange, in: fullRange
                )
            }
            body(decorationRange)
        }
    }

    private func drawQuoteBars(forGlyphRange glyphsToShow: NSRange, at origin: CGPoint) {
        guard let textStorage, textStorage.length > 0 else { return }
        let color = UIColor.secondaryLabel.withAlphaComponent(usesDarkAppearance ? 0.48 : 0.36)

        enumerateVisibleDecoration(.moccaQuoteBlock, forGlyphRange: glyphsToShow) { range in
            let glyphRange = self.glyphRange(
                forCharacterRange: range,
                actualCharacterRange: nil
            )
            guard glyphRange.length > 0,
                  NSIntersectionRange(glyphRange, glyphsToShow).length > 0 else { return }

            let indent = (textStorage.attribute(
                .moccaQuoteIndent,
                at: range.location,
                effectiveRange: nil
            ) as? NSNumber)?.doubleValue ?? 0
            var minY = CGFloat.greatestFiniteMagnitude
            var maxY = -CGFloat.greatestFiniteMagnitude
            self.enumerateLineFragments(forGlyphRange: glyphRange) {
                _, usedRect, _, lineGlyphRange, _ in
                guard NSIntersectionRange(glyphRange, lineGlyphRange).length > 0 else { return }
                minY = min(minY, usedRect.minY)
                maxY = max(maxY, usedRect.maxY)
            }
            guard minY.isFinite, maxY.isFinite, maxY > minY else { return }

            let blockRect = CGRect(
                x: origin.x + CGFloat(indent),
                y: origin.y + minY + 2,
                width: 3,
                height: max(3, maxY - minY - 4)
            )
            color.setFill()
            UIBezierPath(roundedRect: blockRect, cornerRadius: 1.5).fill()
        }
    }

    private func drawInlineCodeBackgrounds(
        forGlyphRange glyphsToShow: NSRange,
        at origin: CGPoint
    ) {
        guard let textStorage, textStorage.length > 0,
              let textContainer = textContainers.first else { return }
        let fillColor = usesDarkAppearance
            ? UIColor.white.withAlphaComponent(0.12)
            : UIColor(red: 236 / 255, green: 236 / 255, blue: 238 / 255, alpha: 1)

        enumerateVisibleDecoration(.moccaInlineCode, forGlyphRange: glyphsToShow) { range in
            let glyphRange = self.glyphRange(
                forCharacterRange: range,
                actualCharacterRange: nil
            )
            guard glyphRange.length > 0,
                  NSIntersectionRange(glyphRange, glyphsToShow).length > 0 else { return }

            self.enumerateLineFragments(forGlyphRange: glyphRange) {
                _, _, _, lineGlyphRange, _ in
                let segmentRange = NSIntersectionRange(glyphRange, lineGlyphRange)
                guard segmentRange.length > 0 else { return }
                var backgroundRect = self.boundingRect(
                    forGlyphRange: segmentRange,
                    in: textContainer
                )
                guard backgroundRect.width > 0, backgroundRect.height > 0 else { return }
                // TextKit includes the paragraph's inter-line spacing in this
                // rectangle. Leave that space clear instead of painting a
                // tall capsule that touches the next wrapped line.
                let characterIndex = self.characterIndexForGlyph(at: segmentRange.location)
                let paragraph = textStorage.attribute(
                    .paragraphStyle, at: characterIndex, effectiveRange: nil
                ) as? NSParagraphStyle
                backgroundRect.size.height = max(1, backgroundRect.height - (paragraph?.lineSpacing ?? 0))
                backgroundRect.origin.x += origin.x
                backgroundRect.origin.y += origin.y
                backgroundRect = backgroundRect.insetBy(dx: -4, dy: -2)

                let path = UIBezierPath(
                    roundedRect: backgroundRect,
                    cornerRadius: min(12, backgroundRect.height * 0.45)
                )
                fillColor.setFill()
                path.fill()
            }
        }
    }
}

/// A completed content layout can move unchanged prose into view without a
/// scroll or text-size event. Reuse the viewport coverage check once at landing.
@MainActor
enum MessageTextViewportDrawing {
    static func refreshAfterLayout(in view: UIView, visibleOnly: Bool = false) {
        if visibleOnly, view.isHidden || view.alpha <= 0 { return }
        if let textView = view as? GlyphSelectableTextView {
            textView.refreshViewportDrawingAfterLayout(visibleOnly: visibleOnly)
            return
        }
        for subview in view.subviews {
            refreshAfterLayout(in: subview, visibleOnly: visibleOnly)
        }
    }
}

/// Experimental drawer lease for duplicate viewport notifications only. Native
/// scrolling, content changes and completed layout continue to refresh at once.
@MainActor
enum DrawerViewportRefreshFreeze {
    static let isEnabled = !ProcessInfo.processInfo.arguments.contains(
        "-disableDrawerViewportFreeze"
    )
    private static var dragging = false
    private static var settling = false
    private(set) static var generation: UInt64 = 0
    static var isActive: Bool { isEnabled && (dragging || settling) }
    private static let pending = NSHashTable<GlyphSelectableTextView>.weakObjects()

    static func setDragging(_ value: Bool) {
        let wasActive = isActive
        dragging = value
        finishTransition(from: wasActive)
    }

    static func setSettling(_ value: Bool) {
        let wasActive = isActive
        settling = value
        finishTransition(from: wasActive)
    }

    static func reset() {
        let wasActive = isActive
        dragging = false
        settling = false
        finishTransition(from: wasActive)
    }

    fileprivate static func deferRefresh(_ textView: GlyphSelectableTextView) {
        pending.add(textView)
    }

    fileprivate static func remove(_ textView: GlyphSelectableTextView) {
        pending.remove(textView)
    }

    private static func finishTransition(from wasActive: Bool) {
        guard wasActive != isActive else { return }
        if isActive {
            generation &+= 1
        } else {
            let views = pending.allObjects
            pending.removeAllObjects()
            for view in views { view.resumeDrawerViewportDrawing() }
        }
    }
}

private struct DrawerViewportRefreshKey: Equatable {
    let generation: UInt64
    let window: ObjectIdentifier
    let scrollView: ObjectIdentifier
    let textBounds: CGRect
    let textFrame: CGRect
    let scrollBounds: CGRect
    let contentOffset: CGPoint
    let contentSize: CGSize
    let adjustedContentInset: UIEdgeInsets
}

private final class GlyphSelectableTextView: UITextView {
    override func copy(_ sender: Any?) {
        if selectedRange.length > 0,
           let source = MarkdownMathRendering.copyableText(attributedText.attributedSubstring(from: selectedRange)) {
            UIPasteboard.general.string = source
        } else {
            super.copy(sender)
        }
    }

    static let initialSelectionLongPressDuration: TimeInterval = 0.28
    private static let viewportOverscan: CGFloat = 720

    var usesSettledDecorationCache: Bool {
        get { decorationLayoutManager.usesSettledDecorationCache }
        set { decorationLayoutManager.usesSettledDecorationCache = newValue }
    }

    override func becomeFirstResponder() -> Bool {
        // A body tap dismisses the composer through the transcript's tap owner.
        // UIKit may deliver its single-tap selection action after the composer
        // has reopened. That completed tap must not steal the new focus. Leave
        // double-tap, long-press and non-touch selection requests to UIKit.
        if !isFirstResponder,
           (gestureRecognizers ?? []).contains(where: {
               guard let tap = $0 as? UITapGestureRecognizer else { return false }
               return tap.numberOfTapsRequired == 1 && tap.state == .ended
           }),
           let input = ComposerTextSelectionInteractionGate.focusedComposerInput,
           input.window === window {
            return false
        }
        return super.becomeFirstResponder()
    }

    // Draw enough text for a growing disclosure before its initial zero-height
    // clip opens. UIKit still clips the displayed layer; outer scroll/window
    // bounds and the existing overscan still bound TextKit drawing work.
    var preparesDisclosureContent = false {
        didSet {
            guard oldValue != preparesDisclosureContent else { return }
            contentDidChangeForViewportDrawing()
        }
    }

    private var didTuneInitialSelectionLongPress = false
    fileprivate let decorationLayoutManager: MarkdownDecorationLayoutManager
    private weak var observedOuterScrollView: UIScrollView?
    private var scrollOffsetObservation: NSKeyValueObservation?
    private var scrollBoundsObservation: NSKeyValueObservation?
    private var coveredViewportRect: CGRect = .null
    private var lastLaidOutSize: CGSize = .zero
    private var drawerViewportRefreshKey: DrawerViewportRefreshKey?
    var usesVisibleGlyphHitTesting = false
    var materializeInitialContent: ((GlyphSelectableTextView) -> Void)?
    fileprivate var versionFlashHostToken: Int?
    fileprivate var versionFlashContext: VersionFlashTextContext?
    fileprivate var versionFlashSegmentIndex: Int?
    fileprivate var versionFlashGeneration = 0
    fileprivate var versionFlashUTF16Length = 0

    init() {
        let textStorage = NSTextStorage()
        let layoutManager = MarkdownDecorationLayoutManager()
        let textContainer = NSTextContainer(size: .zero)
        decorationLayoutManager = layoutManager
        textStorage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(textContainer)
        super.init(frame: .zero, textContainer: textContainer)
        layoutManager.usesDarkAppearance = traitCollection.userInterfaceStyle == .dark
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        attachOuterScrollViewObservationIfNeeded()
        if lastLaidOutSize != bounds.size {
            lastLaidOutSize = bounds.size
            coveredViewportRect = .null
            invalidateViewportDrawingIfNeeded(force: true, reason: "layout-size")
        }
        let isDark = traitCollection.userInterfaceStyle == .dark
        guard decorationLayoutManager.usesDarkAppearance != isDark else { return }
        decorationLayoutManager.usesDarkAppearance = isDark
        let fullRange = NSRange(location: 0, length: textStorage.length)
        decorationLayoutManager.invalidateDisplay(forCharacterRange: fullRange)
        setNeedsDisplay()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, let materialize = materializeInitialContent {
            materializeInitialContent = nil
            materialize(self)
        }
        recordVersionFlashLifecycle(
            "TEXT_WINDOW",
            attached: window != nil
        )
        if window != nil {
            DrawerTextSelectionInteractionGate.register(self)
            tuneInitialSelectionLongPress(to: Self.initialSelectionLongPressDuration)
            attachOuterScrollViewObservationIfNeeded()
            invalidateViewportDrawingIfNeeded(force: true, reason: "window-attach")
        } else {
            previousStreamingProse = nil
            decorationLayoutManager.clearReasoningInk()
            DrawerViewportRefreshFreeze.remove(self)
            drawerViewportRefreshKey = nil
            DrawerTextSelectionInteractionGate.unregister(self)
            detachOuterScrollViewObservation()
        }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        attachOuterScrollViewObservationIfNeeded()
    }

    override func caretRect(for position: UITextPosition) -> CGRect {
        .zero
    }

    // Compare the renderer's inputs. TextKit can substitute fonts in its storage.
    private var previousStreamingProse: NSAttributedString?

    func installProse(_ next: NSAttributedString, updatingTail: Bool) {
        if updatingTail {
            // Keep only the most recent renderer input. TextKit may substitute
            // fallback fonts in its storage. Leave live layout on the normal path.
            previousStreamingProse = next.length >= 1_024 ? next.copy() as? NSAttributedString : nil
            attributedText = next
            return
        }
        let previous = previousStreamingProse
        previousStreamingProse = nil
        guard let previous, previous.length == textStorage.length,
              next.length >= previous.length,
              !hasInteractiveRuns(previous), !hasInteractiveRuns(next) else {
            attributedText = next
            return
        }

        // Replace whole paragraphs, including the moving fade. Cutting through
        // a paragraph can change wrapping when TextKit fixes fallback fonts.
        let tail = NSRange(location: previous.length - 32, length: 32)
        let cut = (previous.string as NSString).paragraphRange(for: tail).location
        let prefix = NSRange(location: 0, length: cut)
        guard cut > 0, (next.string as NSString).paragraphRange(for: tail).location == cut,
              previous.attributedSubstring(from: prefix).isEqual(to: next.attributedSubstring(from: prefix)) else {
            attributedText = next
            return
        }
        textStorage.replaceCharacters(
            in: NSRange(location: cut, length: previous.length - cut),
            with: next.attributedSubstring(from: NSRange(location: cut, length: next.length - cut))
        )
    }

    private func hasInteractiveRuns(_ text: NSAttributedString) -> Bool {
        var found = false
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length),
                                 options: .longestEffectiveRangeNotRequired) { attributes, _, stop in
            if attributes[.attachment] != nil || attributes[.link] != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    func contentDidChangeForViewportDrawing() {
        coveredViewportRect = .null
        decorationLayoutManager.permittedDrawingRect = .null
        invalidateViewportDrawingIfNeeded(force: true, reason: "content-change")
    }

    func configureVersionFlashTrace(
        hostToken: Int?,
        context: VersionFlashTextContext?,
        segmentIndex: Int?,
        generation: Int,
        utf16Length: Int
    ) {
        guard VersionFlashTrace.isEnabled else { return }
        versionFlashHostToken = hostToken
        versionFlashContext = context
        versionFlashSegmentIndex = segmentIndex
        versionFlashGeneration = generation
        versionFlashUTF16Length = utf16Length
        decorationLayoutManager.versionFlashHostToken = hostToken
        decorationLayoutManager.versionFlashContext = context
        decorationLayoutManager.versionFlashSegmentIndex = segmentIndex
        decorationLayoutManager.versionFlashGeneration = generation
        decorationLayoutManager.versionFlashUTF16Length = utf16Length
    }

    private func recordVersionFlashLifecycle(
        _ event: String,
        attached: Bool
    ) {
        guard let traceContext = versionFlashContext,
              let hostToken = versionFlashHostToken else { return }
        VersionFlashTrace.record(
            "\(event)"
                + " host=h\(hostToken)"
                + " attached=\(attached)"
                + " gen=\(versionFlashGeneration)"
                + " seg=\(versionFlashSegmentIndex.map { String($0) } ?? "nil")"
                + " len=\(versionFlashUTF16Length)"
                + " \(traceContext.traceSummary)"
        )
    }

    func refreshViewportDrawingAfterLayout(visibleOnly: Bool = false) {
        // A cell-placement handoff only repairs currently exposed prose. An
        // inner host may still be clipped while SwiftUI lays it out; do not
        // clear previously valid coverage from this additional entry point.
        if visibleOnly {
            let rect = currentClippedVisibleRect()
            guard !rect.isNull, !rect.isEmpty else { return }
        }
        invalidateViewportDrawingIfNeeded(force: false, reason: "content-layout")
    }

    func resumeDrawerViewportDrawing() {
        drawerViewportRefreshKey = nil
        invalidateViewportDrawingIfNeeded(force: false, reason: "drawer-resume")
    }

    private func currentDrawerViewportRefreshKey() -> DrawerViewportRefreshKey? {
        guard DrawerViewportRefreshFreeze.isActive,
              let window, let scrollView = observedOuterScrollView else { return nil }
        return DrawerViewportRefreshKey(
            generation: DrawerViewportRefreshFreeze.generation,
            window: ObjectIdentifier(window),
            scrollView: ObjectIdentifier(scrollView),
            textBounds: bounds,
            textFrame: frame,
            scrollBounds: scrollView.bounds,
            contentOffset: scrollView.contentOffset,
            contentSize: scrollView.contentSize,
            adjustedContentInset: scrollView.adjustedContentInset
        )
    }

    private func attachOuterScrollViewObservationIfNeeded() {
        let candidate = sequence(
            first: superview,
            next: { $0?.superview }
        )
        .compactMap { $0 as? UIScrollView }
        .first

        guard observedOuterScrollView !== candidate else { return }
        detachOuterScrollViewObservation()
        observedOuterScrollView = candidate
        guard let candidate else { return }

        scrollOffsetObservation = candidate.observe(
            \.contentOffset,
            options: [.new]
        ) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.invalidateViewportDrawingIfNeeded(
                    force: false,
                    reason: "outer-content-offset"
                )
            }
        }
        scrollBoundsObservation = candidate.observe(
            \.bounds,
            options: [.new]
        ) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.invalidateViewportDrawingIfNeeded(
                    force: false,
                    reason: "outer-bounds"
                )
            }
        }
        invalidateViewportDrawingIfNeeded(force: true, reason: "observer-attach")
    }

    private func detachOuterScrollViewObservation() {
        scrollOffsetObservation?.invalidate()
        scrollOffsetObservation = nil
        scrollBoundsObservation?.invalidate()
        scrollBoundsObservation = nil
        observedOuterScrollView = nil
        coveredViewportRect = .null
        drawerViewportRefreshKey = nil
    }

    private func invalidateViewportDrawingIfNeeded(
        force: Bool,
        reason: String
    ) {
        guard window != nil else {
            return
        }
        let freezeKey = currentDrawerViewportRefreshKey()
        if !force,
           reason == "outer-content-offset" || reason == "outer-bounds",
           let freezeKey, drawerViewportRefreshKey == freezeKey {
            DrawerViewportRefreshFreeze.deferRefresh(self)
            return
        }
        let visibleRect = currentClippedVisibleRect()
        guard !visibleRect.isNull, !visibleRect.isEmpty else {
            drawerViewportRefreshKey = nil
            coveredViewportRect = .null
            decorationLayoutManager.permittedDrawingRect = .null
            return
        }
        // Prepare horizontal coverage once before deferring notifications.
        // Closing exposes more of the real text; it must already be drawable.
        let requiredRect = freezeKey != nil
            ? CGRect(x: bounds.minX, y: visibleRect.minY,
                     width: bounds.width, height: visibleRect.height)
            : visibleRect
        drawerViewportRefreshKey = freezeKey
        if freezeKey != nil { DrawerViewportRefreshFreeze.deferRefresh(self) }
        guard force || !coveredViewportRect.contains(requiredRect) else {
            return
        }

        let nextCoverage = requiredRect
            .insetBy(dx: 0, dy: -Self.viewportOverscan)
            .intersection(bounds)
        coveredViewportRect = nextCoverage
        decorationLayoutManager.permittedDrawingRect = nextCoverage.offsetBy(
            dx: -textContainerInset.left,
            dy: -textContainerInset.top
        )
        let fullRange = NSRange(location: 0, length: textStorage.length)
        decorationLayoutManager.invalidateDisplay(forCharacterRange: fullRange)
        setNeedsDisplay(nextCoverage)
    }

    private func currentClippedVisibleRect() -> CGRect {
        guard let window else { return .null }
        var visibleRect = convert(window.bounds, from: window).intersection(bounds)
        var ancestor = superview
        while let view = ancestor {
            if view is UIScrollView || (view.clipsToBounds && !preparesDisclosureContent) {
                visibleRect = visibleRect.intersection(
                    convert(view.bounds, from: view)
                )
            }
            ancestor = view.superview
        }
        return visibleRect
    }

    func tuneInitialSelectionLongPress(to duration: TimeInterval) {
        guard !didTuneInitialSelectionLongPress else { return }
        let candidates = (gestureRecognizers ?? [])
            .compactMap { $0 as? UILongPressGestureRecognizer }
            .filter {
                $0.numberOfTouchesRequired == 1
                    && $0.numberOfTapsRequired == 0
                    && (0.45...0.60).contains($0.minimumPressDuration)
            }
        guard candidates.count == 1, let recognizer = candidates.first else { return }
        recognizer.minimumPressDuration = duration
        didTuneInitialSelectionLongPress = true
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard super.point(inside: point, with: event) else { return false }
        if selectedRange.length > 0, isPointNearSelection(point) {
            return true
        }
        return usesVisibleGlyphHitTesting
            ? isPointNearVisibleGlyph(point)
            : isPointNearGlyph(point)
    }

    func isBlankReactionPoint(_ point: CGPoint) -> Bool {
        guard bounds.contains(point) else { return false }
        if selectedRange.length > 0, isPointNearSelection(point) {
            return false
        }
        return !isPointNearVisibleGlyph(point)
    }

    private func isPointNearGlyph(_ point: CGPoint) -> Bool {
        guard textStorage.length > 0 else { return false }
        layoutManager.ensureLayout(for: textContainer)

        let textPoint = CGPoint(
            x: point.x - textContainerInset.left,
            y: point.y - textContainerInset.top
        )
        guard textPoint.x >= 0,
              textPoint.y >= 0,
              textPoint.x <= textContainer.size.width else { return false }

        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: textPoint,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        guard glyphIndex < layoutManager.numberOfGlyphs else { return false }

        var effectiveRange = NSRange(location: 0, length: 0)
        let lineRect = layoutManager.lineFragmentUsedRect(
            forGlyphAt: glyphIndex,
            effectiveRange: &effectiveRange
        )
        guard lineRect.insetBy(dx: -5, dy: -7).contains(textPoint) else { return false }

        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: glyphIndex, length: 1),
            in: textContainer
        )
        return glyphRect.insetBy(dx: -4, dy: -7).contains(textPoint)
    }

    private func isPointNearVisibleGlyph(_ point: CGPoint) -> Bool {
        guard textStorage.length > 0 else { return false }
        layoutManager.ensureLayout(for: textContainer)

        let textPoint = CGPoint(
            x: point.x - textContainerInset.left,
            y: point.y - textContainerInset.top
        )
        guard textPoint.x >= 0,
              textPoint.y >= 0,
              textPoint.x <= textContainer.size.width else { return false }

        let horizontalTolerance: CGFloat = 5
        let verticalTolerance: CGFloat = 7
        let hitRect = CGRect(
            x: textPoint.x - horizontalTolerance,
            y: textPoint.y - verticalTolerance,
            width: horizontalTolerance * 2,
            height: verticalTolerance * 2
        )
        let candidateRange = layoutManager.glyphRange(
            forBoundingRect: hitRect,
            in: textContainer
        )
        guard candidateRange.length > 0 else { return false }

        let source = textStorage.string as NSString
        let upperBound = min(NSMaxRange(candidateRange), layoutManager.numberOfGlyphs)
        guard candidateRange.location < upperBound else { return false }

        for glyphIndex in candidateRange.location..<upperBound {
            let characterIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
            if characterIndex < source.length {
                switch source.character(at: characterIndex) {
                case 0x000A, 0x000D, 0x2028, 0x2029:
                    continue
                default:
                    break
                }
            }

            let glyphRect = layoutManager.boundingRect(
                forGlyphRange: NSRange(location: glyphIndex, length: 1),
                in: textContainer
            )
            guard glyphRect.width > 0, glyphRect.height > 0 else { continue }
            if glyphRect.insetBy(
                dx: -horizontalTolerance,
                dy: -verticalTolerance
            ).contains(textPoint) {
                return true
            }
        }
        return false
    }

}

// Both prose and code use native selections and the same outside-tap policy.
// Only message views register with the gate; the composer keeps its own owner.
fileprivate extension UITextView {
    func clearSelection(resign: Bool = true) {
        DrawerTextSelectionInteractionGate.cancelAutoscroll(in: self)
        selectedRange = NSRange(location: 0, length: 0)
        if resign {
            resignFirstResponder()
        }
    }

    func isPointNearSelection(_ point: CGPoint) -> Bool {
        guard let selectedTextRange else { return false }
        return selectionRects(for: selectedTextRange)
            .map { $0.rect.insetBy(dx: -24, dy: -24) }
            .contains { $0.contains(point) }
    }

    var ownsCurrentSelectionTouch: Bool {
        guard window != nil, selectedRange.length > 0 else { return false }

        // The drawer recognizer lives above the UITextView in the UIKit view
        // hierarchy. Reading its live touch location makes this independent of
        // private selection-handle view or recognizer class names.
        var ancestor: UIView? = self
        while let current = ancestor {
            if (current.gestureRecognizers ?? []).contains(where: activeTouchIsNearSelection) {
                return true
            }
            ancestor = current.superview
        }
        return false
    }

    private func activeTouchIsNearSelection(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer.isEnabled, recognizer.numberOfTouches > 0 else { return false }
        switch recognizer.state {
        case .possible, .began, .changed:
            break
        case .ended, .cancelled, .failed:
            return false
        @unknown default:
            return false
        }
        return (0..<recognizer.numberOfTouches).contains { touchIndex in
            isPointNearSelection(recognizer.location(ofTouch: touchIndex, in: self))
        }
    }

}

private final class HorizontalRuleTextAttachment: NSTextAttachment {}

private extension NSAttributedString.Key {
    static let moccaQuoteBlock = NSAttributedString.Key("MoccaQuoteBlock")
    static let moccaQuoteIndent = NSAttributedString.Key("MoccaQuoteIndent")
    static let moccaInlineCode = NSAttributedString.Key("MoccaInlineCode")
}

/// Runs after Markdown has identified actual links and protected literal code.
/// It never rewrites a message, guesses a numeric reference, or splits a block.
private enum NativeCitationRenderer {
    private static let reference = try! NSRegularExpression(
        pattern: #"(?<![\\!\[])\[([A-Za-z0-9_-]{3,128})\](?![\[\(:\]])"#
    )

    static func apply(to text: NSMutableAttributedString, markdown: String, sources: [MessageCitationSource]) {
        guard !sources.isEmpty, text.length > 0 else { return }
        let original = text.string as NSString
        let all = NSRange(location: 0, length: original.length)
        var replacements: [(NSRange, MessageCitationSource)] = []
        let cited = sources.filter(\.isNativeCitation)
        let hasReferences = sources.contains(where: { $0.nativeReferenceIDs?.isEmpty == false })
        if !cited.isEmpty || hasReferences {
            var destinations: [(NSRange, URL)] = []
            text.enumerateAttribute(.link, in: all) { value, range, _ in
                let link = (value as? URL)?.absoluteString ?? (value as? String)
                guard let link, text.attribute(.attachment, at: range.location, effectiveRange: nil) == nil else { return }
                if link.hasPrefix("search-result://") {
                    let mapped = sources.filter { $0.nativeReferenceIDs?.contains(link) == true }
                    if mapped.count == 1 { destinations.append((range, mapped[0].url)) }
                    return
                }
                let intent = text.attribute(.init("NSInlinePresentationIntent"), at: range.location, effectiveRange: nil) as? NSNumber
                guard (intent?.intValue ?? 0) & 4 == 0,
                      let source = cited.first(where: { $0.url.absoluteString == link }) else { return }
                let label = original.substring(with: range)
                guard label.lowercased() == source.siteName || label.lowercased() == source.url.host?.lowercased()
                        || label == link else { return }
                var anchor = range
                // Parentheses emitted with a standalone domain are part of this
                // citation. Preserve punctuation around ordinary prose links.
                if range.location > 0, NSMaxRange(range) < original.length,
                   original.character(at: range.location - 1) == 40,
                   original.character(at: NSMaxRange(range)) == 41,
                   markdown.contains("([\(label)](") {
                    anchor = NSRange(location: range.location - 1, length: range.length + 2)
                }
                replacements.append((anchor, source))
            }
            for (range, url) in destinations { text.addAttribute(.link, value: url, range: range) }
        }

        // Mistral can stream split [sourceID] references across function rounds.
        // Wait for the entire token and require an exact, unambiguous tool ID.
        if hasReferences, markdown.contains("[") {
            for match in reference.matches(in: text.string, range: all) {
                let id = original.substring(with: match.range(at: 1))
                let matches = sources.filter { $0.nativeReferenceIDs?.contains(id) == true }
                guard matches.count == 1, id.contains(where: { $0.isLetter }),
                      !markdown.contains("\\[\(id)]"), !markdown.contains("[\(id)]:") else { continue }
                var literal = false
                text.enumerateAttributes(in: match.range) { attributes, _, stop in
                    let intent = attributes[.init("NSInlinePresentationIntent")] as? NSNumber
                    if attributes[.link] != nil || (intent?.intValue ?? 0) & 4 != 0 {
                        literal = true
                        stop.pointee = true
                    }
                }
                if !literal { replacements.append((match.range, matches[0])) }
            }
        }
        var boundary = original.length
        for (range, source) in replacements.sorted(by: { $0.0.location > $1.0.location }) {
            guard NSMaxRange(range) <= boundary else { continue }
            text.replaceCharacters(in: range, with: CitationPillRenderer.attributedString(for: source, favicon: nil))
            boundary = range.location
        }
    }
}

private struct CitationMarkupToken {
    let marker: String
    let source: MessageCitationSource
}

private enum CitationMarkupResolver {
    private static let expression = try! NSRegularExpression(
        pattern: #"\[(?:citation|source)\]\s*\(([^\s\)]+)\)"#,
        options: [.caseInsensitive]
    )

    static func prepare(
        _ source: String,
        citationSources: [MessageCitationSource]
    ) -> (markdown: String, tokens: [CitationMarkupToken]) {
        let fullRange = NSRange(source.startIndex..<source.endIndex, in: source)
        let literals = MarkdownLiteralRanges(source, isStreaming: true)
        let matches = expression.matches(in: source, range: fullRange).filter {
            literals.allowsMarker(at: $0.range.location)
        }
        guard !matches.isEmpty else { return (source, []) }

        var markdown = source
        var tokens: [CitationMarkupToken] = []
        var reservedMarkers = Set<Character>(source)

        for (offset, match) in matches.enumerated().reversed() {
            guard let destinationRange = Range(match.range(at: 1), in: source),
                  let matchRange = Range(match.range(at: 0), in: markdown) else {
                continue
            }
            let destination = String(source[destinationRange])
            let resolvedSource = citationSources.first(where: { $0.matches(destination: destination) })
                ?? placeholderSource(destination: destination, ordinal: offset, sources: citationSources)
                ?? fallbackSource(destination: destination, index: offset + 1)
            guard let resolvedSource else {
                // A model can cite a retained result from an older turn after
                // its source metadata has left the visible message window.
                // Never leak the orphan markup as a blue "citation" link.
                markdown.replaceSubrange(matchRange, with: "")
                continue
            }

            let marker = nextMarker(startingAt: offset, reserved: &reservedMarkers)
            markdown.replaceSubrange(matchRange, with: String(marker))
            tokens.append(CitationMarkupToken(marker: String(marker), source: resolvedSource))
        }
        return (markdown, tokens)
    }

    private static func placeholderSource(
        destination: String,
        ordinal: Int,
        sources: [MessageCitationSource]
    ) -> MessageCitationSource? {
        guard !sources.isEmpty else { return nil }
        let normalized = destination
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard normalized == "citation" || normalized == "source" else { return nil }
        return sources[min(ordinal, sources.count - 1)]
    }

    private static func fallbackSource(
        destination: String,
        index: Int
    ) -> MessageCitationSource? {
        guard let url = URL(string: destination),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return MessageCitationSource(
            index: index,
            providerID: "url-\(index)",
            title: "",
            url: url
        )
    }

    private static func nextMarker(
        startingAt offset: Int,
        reserved: inout Set<Character>
    ) -> Character {
        var scalarValue = UInt32(0xE100 + (offset % 0x0800))
        while let scalar = UnicodeScalar(scalarValue) {
            let candidate = Character(scalar)
            if reserved.insert(candidate).inserted {
                return candidate
            }
            scalarValue += 1
        }
        return "\u{E0FF}"
    }
}

private enum CitationPillRenderer {
    static func attributedString(
        for source: MessageCitationSource,
        favicon: UIImage?
    ) -> NSAttributedString {
        if source.useTextLabel {
            // TextKit exposes an attachment link without a spoken name on some
            // systems. Keep a real, selectable domain label for assistive input.
            return NSAttributedString(string: source.siteName, attributes: [.link: source.url])
        }
        let image = pillImage(source: source, favicon: favicon)
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(
            x: 0,
            y: -4,
            width: image.size.width,
            height: image.size.height
        )
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttribute(
            .link,
            value: source.url,
            range: NSRange(location: 0, length: result.length)
        )
        result.append(NSAttributedString(string: "\u{2009}"))
        return result
    }

    private static func pillImage(
        source: MessageCitationSource,
        favicon: UIImage?
    ) -> UIImage {
        let height: CGFloat = 22
        let iconSize: CGFloat = 14
        let horizontalPadding: CGFloat = 6
        let iconTextSpacing: CGFloat = 4
        let font = UIFont.systemFont(ofSize: 11.5, weight: .semibold)
        let label = clippedSiteName(source.siteName)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.secondaryLabel
        ]
        let labelWidth = ceil((label as NSString).size(withAttributes: attributes).width)
        let width = horizontalPadding + iconSize + iconTextSpacing + labelWidth + horizontalPadding

        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(
            size: CGSize(width: width, height: height),
            format: format
        ).image { context in
            UIColor.tertiarySystemFill.setFill()
            UIBezierPath(
                roundedRect: CGRect(origin: .zero, size: CGSize(width: width, height: height)),
                cornerRadius: height / 2
            ).fill()

            let iconRect = CGRect(
                x: horizontalPadding,
                y: (height - iconSize) / 2,
                width: iconSize,
                height: iconSize
            )
            if let favicon {
                context.cgContext.saveGState()
                UIBezierPath(ovalIn: iconRect).addClip()
                favicon.draw(in: iconRect)
                context.cgContext.restoreGState()
            } else if let globe = UIImage(systemName: "globe")?.withTintColor(
                .secondaryLabel,
                renderingMode: .alwaysOriginal
            ) {
                globe.draw(in: iconRect.insetBy(dx: 0.5, dy: 0.5))
            }

            let labelRect = CGRect(
                x: iconRect.maxX + iconTextSpacing,
                y: (height - font.lineHeight) / 2,
                width: labelWidth,
                height: font.lineHeight
            )
            (label as NSString).draw(in: labelRect, withAttributes: attributes)
        }
    }

    private static func clippedSiteName(_ value: String) -> String {
        let cleaned = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > 22 else { return cleaned.isEmpty ? ErrorLocalization.lookup("来源") : cleaned }
        return String(cleaned.prefix(20)) + "…"
    }
}

private enum InlineCodeReadingStyle {
    // Resolve once while preparing attributed text, never during scrolling or
    // drawing. Paragraphs without code keep their existing reading rhythm.
    static func applySpacing(to text: NSMutableAttributedString, fontSize: CGFloat) {
        guard text.length > 0 else { return }
        let source = text.string as NSString
        var paragraphs: [NSRange] = []
        var lastEnd = 0
        text.enumerateAttribute(.moccaInlineCode, in: NSRange(location: 0, length: text.length)) {
            value, range, _ in
            guard (value as? Bool) == true else { return }
            var cursor = max(range.location, lastEnd)
            while cursor < NSMaxRange(range) {
                let paragraph = source.paragraphRange(for: NSRange(location: cursor, length: 0))
                paragraphs.append(paragraph)
                lastEnd = NSMaxRange(paragraph)
                cursor = lastEnd
            }
        }
        for paragraph in paragraphs {
            let existing = text.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil)
                as? NSParagraphStyle
            let style = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            style.lineSpacing = max(style.lineSpacing, fontSize * 0.7)
            style.paragraphSpacing = max(style.paragraphSpacing, fontSize * 0.5)
            text.addAttribute(.paragraphStyle, value: style, range: paragraph)
        }
    }
}

/// Keep fullwidth parentheses at their nominal width in system-font prose.
/// Explicit zero kerning prevents the UI fallback font from tightening these
/// glyphs; the stored string, other glyphs and custom fonts remain unchanged.
@MainActor
private enum FullwidthParenthesisTypography {
    static func apply(to text: NSMutableAttributedString, fontName: String?) {
        guard fontName?.isEmpty ?? true else { return }
        let source = text.string as NSString
        for index in 0..<source.length {
            let character = source.character(at: index)
            guard character == 0xFF08 || character == 0xFF09,
                  text.attribute(.moccaInlineCode, at: index, effectiveRange: nil) == nil,
                  text.attribute(.kern, at: index, effectiveRange: nil) == nil else { continue }
            text.addAttribute(.kern, value: 0, range: NSRange(location: index, length: 1))
        }
    }
}

@MainActor
private enum UnifiedSelectableProseBuilder {
    private static let horizontalRuleLightImage = solidImage(
        color: UIColor(red: 198 / 255, green: 198 / 255, blue: 208 / 255, alpha: 0.40)
    )
    private static let horizontalRuleDarkImage = solidImage(
        color: UIColor(red: 69 / 255, green: 70 / 255, blue: 79 / 255, alpha: 0.40)
    )

    static func makePlainText(
        _ text: String,
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        textColor: UIColor,
        fontName: String?
    ) -> NSAttributedString {
        let result = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: AppFontStore.uiFont(postScriptName: fontName, size: fontSize),
                .foregroundColor: textColor
            ]
        )
        guard result.length > 0 else { return result }
        result.addAttribute(
            .paragraphStyle,
            value: paragraphStyle(lineSpacing: lineSpacing, paragraphSpacing: 0),
            range: NSRange(location: 0, length: result.length)
        )
        FullwidthParenthesisTypography.apply(to: result, fontName: fontName)
        return result
    }

    static func makeAttributedText(
        blocks: [MarkdownRenderBlock],
        fontSize: CGFloat,
        lineSpacing: CGFloat,
        listItemSpacing: CGFloat,
        blockSpacingScale: CGFloat,
        textColor: UIColor,
        largeHeadingColor: UIColor?,
        smallHeadingColor: UIColor?,
        fontName: String?,
        citationSources: [MessageCitationSource] = [],
        citationFavicons: [String: UIImage] = [:],
        assistantColors: AssistantTextColors? = nil
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseFont = AppFontStore.uiFont(postScriptName: fontName, size: fontSize)
        let resolvedBlockSpacingScale = min(max(blockSpacingScale, 0.5), 1.5)

        for (index, block) in blocks.enumerated() {
            if index > 0 {
                result.append(
                    NSAttributedString(
                        string: "\n",
                        attributes: [
                            .font: baseFont,
                            .foregroundColor: textColor
                        ]
                    )
                )
            }

            let start = result.length
            let isQuoteContent = block.layout.quoteDepth > 0
            let next = index + 1 < blocks.count ? blocks[index + 1] : nil
            switch block.kind {
            case let .text(value):
                result.append(
                    inlineText(
                        value,
                        baseFont: baseFont,
                        fontName: fontName,
                        lineSpacing: lineSpacing,
                        paragraphSpacing: isQuoteContent ? 0 : scaledBlockSpacing(
                            MarkdownReadingRhythm.bodyBlockSpacing,
                            scale: resolvedBlockSpacingScale
                        ),
                        textColor: textColor,
                        citationSources: citationSources,
                        citationFavicons: citationFavicons,
                        assistantColors: assistantColors
                    )
                )

            case let .heading(level, value):
                let weight = headingWeight(level: level)
                let headingFont = AppFontStore.uiFont(
                    postScriptName: fontName,
                    size: MarkdownReadingRhythm.headingSize(level: level, baseFontSize: fontSize),
                    weight: weight
                )
                result.append(
                    inlineText(
                        value,
                        baseFont: headingFont,
                        fontName: fontName,
                        baseWeight: weight,
                        lineSpacing: lineSpacing,
                        paragraphSpacing: isQuoteContent ? 0 : scaledBlockSpacing(
                            MarkdownReadingRhythm.headingBlockSpacing,
                            scale: resolvedBlockSpacingScale
                        ),
                        textColor: (level <= 2 ? largeHeadingColor : smallHeadingColor) ?? textColor,
                        citationSources: citationSources,
                        citationFavicons: citationFavicons,
                        assistantColors: assistantColors
                    )
                )

            case let .list(entries):
                let spacing: CGFloat
                if next?.layout.parentMarker != nil {
                    spacing = 0
                } else if let next, case .list = next.kind {
                    spacing = lineSpacing + listItemSpacing
                } else {
                    spacing = scaledBlockSpacing(MarkdownReadingRhythm.listBlockSpacing, scale: resolvedBlockSpacingScale)
                }
                appendList(
                    entries,
                    trailingSpacing: spacing,
                    to: result,
                    baseFont: baseFont,
                    fontName: fontName,
                    lineSpacing: lineSpacing,
                    listItemSpacing: listItemSpacing,
                    textColor: textColor,
                    citationSources: citationSources,
                    citationFavicons: citationFavicons,
                    assistantColors: assistantColors
                )

            case .horizontalRule:
                appendHorizontalRule(
                    to: result,
                    baseFont: baseFont,
                    verticalSpacing: scaledBlockSpacing(
                        MarkdownReadingRhythm.horizontalRuleVerticalSpacing,
                        scale: resolvedBlockSpacingScale
                    )
                )

            case .code, .table:
                break
            }
            let layout = block.layout
            if result.length > start, isQuoteContent || layout.parentMarker != nil {
                let spacing: CGFloat
                if layout.parentMarker == nil {
                    spacing = scaledBlockSpacing(MarkdownReadingRhythm.quoteBlockSpacing, scale: resolvedBlockSpacingScale)
                } else if let next, case .list = next.kind {
                    spacing = lineSpacing + listItemSpacing
                } else {
                    spacing = scaledBlockSpacing(MarkdownReadingRhythm.listBlockSpacing, scale: resolvedBlockSpacingScale)
                }
                applyContainer(layout, to: result, from: start, id: block.id, font: baseFont,
                               lineSpacing: lineSpacing, paragraphSpacing: spacing)
            }
        }
        InlineCodeReadingStyle.applySpacing(to: result, fontSize: fontSize)
        return result
    }

    // Base the indent on this marker alone. Later items cannot push an
    // already visible quotation back and forth as the list grows.
    private static func markerColumn(_ marker: String, depth: Int, font: UIFont) -> CGFloat {
        let ordered = marker != "•"
        let width = ceil((marker as NSString).size(withAttributes: [.font: font]).width)
        let digit = ordered ? ceil(("0." as NSString).size(withAttributes: [.font: font]).width) : 0
        return CGFloat(depth) * font.pointSize + max(width, digit) + (ordered ? 12 : 9)
    }

    static func leadingIndent(_ layout: MarkdownBlockLayout, font: UIFont) -> CGFloat {
        let indent = layout.parentMarker.map {
            markerColumn($0, depth: max(0, layout.listDepth - 1), font: font)
        } ?? 0
        return indent + CGFloat(max(0, layout.quoteDepth - 1)) * 13
    }

    private static func appendList(
        _ entries: [MarkdownListEntry],
        trailingSpacing: CGFloat,
        to result: NSMutableAttributedString,
        baseFont: UIFont,
        fontName: String?,
        lineSpacing: CGFloat,
        listItemSpacing: CGFloat,
        textColor: UIColor,
        citationSources: [MessageCitationSource],
        citationFavicons: [String: UIImage],
        assistantColors: AssistantTextColors?
    ) {
        for (index, entry) in entries.enumerated() {
            let leadingIndent = 6 + CGFloat(entry.depth) * baseFont.pointSize
            let markerColumnWidth = markerColumn(entry.marker, depth: entry.depth, font: baseFont)

            if index > 0 {
                result.append(
                    NSAttributedString(
                        string: "\n",
                        attributes: [
                            .font: baseFont,
                            .foregroundColor: textColor
                        ]
                    )
                )
            }

            let line = NSMutableAttributedString(
                string: "\(entry.marker)\t",
                attributes: [
                    .font: baseFont,
                    .foregroundColor: textColor
                ]
            )
            line.append(
                inlineText(
                    entry.content,
                    baseFont: baseFont,
                    fontName: fontName,
                    lineSpacing: lineSpacing,
                    paragraphSpacing: 0,
                    textColor: textColor,
                    citationSources: citationSources,
                    citationFavicons: citationFavicons,
                    assistantColors: assistantColors
                )
            )

            let style = paragraphStyle(
                lineSpacing: lineSpacing,
                paragraphSpacing: index == entries.count - 1
                    ? trailingSpacing
                    : lineSpacing + listItemSpacing
            )
            style.firstLineHeadIndent = leadingIndent
            style.headIndent = markerColumnWidth
            style.tabStops = [
                NSTextTab(
                    textAlignment: .left,
                    location: markerColumnWidth,
                    options: [:]
                )
            ]
            style.defaultTabInterval = markerColumnWidth
            line.addAttribute(
                .paragraphStyle,
                value: style,
                range: NSRange(location: 0, length: line.length)
            )
            result.append(line)
        }
    }

    private static func applyContainer(
        _ layout: MarkdownBlockLayout, to text: NSMutableAttributedString, from start: Int,
        id: Int, font: UIFont, lineSpacing: CGFloat, paragraphSpacing: CGFloat
    ) {
        let indent = leadingIndent(layout, font: font)
        let offset = indent + (layout.quoteDepth > 0 ? 13 : 0)
        let range = NSRange(location: start, length: text.length - start)
        text.enumerateAttribute(.paragraphStyle, in: range) { value, span, _ in
            let style = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle
                ?? paragraphStyle(lineSpacing: lineSpacing, paragraphSpacing: 0)
            if style.firstLineHeadIndent != 0 || style.headIndent != 0 {
                style.tabStops = style.tabStops.map {
                    NSTextTab(textAlignment: $0.alignment, location: $0.location + offset, options: $0.options)
                }
            }
            style.firstLineHeadIndent += offset
            style.headIndent += offset
            text.addAttribute(.paragraphStyle, value: style, range: span)
        }
        // The gap belongs only after the final paragraph of this container.
        let tail = (text.string as NSString).paragraphRange(for: NSRange(location: text.length - 1, length: 0))
        if let style = (text.attribute(.paragraphStyle, at: tail.location, effectiveRange: nil) as? NSParagraphStyle)?
            .mutableCopy() as? NSMutableParagraphStyle {
            style.paragraphSpacing = max(0, paragraphSpacing - lineSpacing)
            text.addAttribute(.paragraphStyle, value: style, range: NSIntersectionRange(range, tail))
        }
        if layout.quoteDepth > 0 {
            text.addAttributes([.moccaQuoteBlock: "quote-\(id)", .moccaQuoteIndent: indent], range: range)
        }
    }

    private static func appendHorizontalRule(
        to result: NSMutableAttributedString,
        baseFont: UIFont,
        verticalSpacing: CGFloat
    ) {
        let attachment = HorizontalRuleTextAttachment()
        attachment.image = UITraitCollection.current.userInterfaceStyle == .dark
            ? horizontalRuleDarkImage
            : horizontalRuleLightImage
        attachment.bounds = CGRect(x: 0, y: 4, width: 1, height: 1)
        let rule = NSMutableAttributedString(attachment: attachment)
        let style = paragraphStyle(
            lineSpacing: 0,
            paragraphSpacing: verticalSpacing
        )
        style.paragraphSpacingBefore = verticalSpacing
        rule.addAttributes(
            [
                .font: baseFont,
                .paragraphStyle: style
            ],
            range: NSRange(location: 0, length: rule.length)
        )
        result.append(rule)
    }

    private static func scaledBlockSpacing(_ spacing: CGFloat, scale: CGFloat) -> CGFloat {
        spacing * min(max(scale, 0.5), 1.5)
    }

    private static func solidImage(color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
    }

    private static func inlineText(
        _ source: String,
        baseFont: UIFont,
        fontName: String?,
        baseWeight: UIFont.Weight = .regular,
        lineSpacing: CGFloat,
        paragraphSpacing: CGFloat,
        textColor: UIColor,
        citationSources: [MessageCitationSource],
        citationFavicons: [String: UIImage],
        assistantColors: AssistantTextColors?
    ) -> NSMutableAttributedString {
        let native = citationSources.filter { $0.nativeReferenceIDs != nil }
        let prepared = CitationMarkupResolver.prepare(
            source,
            citationSources: native.isEmpty ? citationSources : citationSources.filter { $0.nativeReferenceIDs == nil }
        )
        let math = MarkdownMathSyntax.prepare(prepared.markdown)
        let parse = MarkdownRenderCache.attributedText(for:)
        let richText = assistantColors?.rendered(math.markdown, parse: parse) ?? parse(math.markdown)
        let rendered = NSMutableAttributedString(attributedString: NSAttributedString(richText))

        for token in prepared.tokens {
            let range = (rendered.string as NSString).range(of: token.marker)
            guard range.location != NSNotFound else { continue }
            rendered.replaceCharacters(
                in: range,
                with: CitationPillRenderer.attributedString(
                    for: token.source,
                    favicon: citationFavicons[token.source.faviconKey]
                )
            )
        }
        if !native.isEmpty {
            NativeCitationRenderer.apply(to: rendered, markdown: source, sources: native)
        }
        let fullRange = NSRange(location: 0, length: rendered.length)
        guard fullRange.length > 0 else { return rendered }

        if assistantColors?.enabled == true && math.markdown.contains("{{color:") {
            rendered.enumerateAttribute(.foregroundColor, in: fullRange) { value, range, _ in
                if value == nil { rendered.addAttribute(.foregroundColor, value: textColor, range: range) }
            }
        } else {
            rendered.addAttribute(.foregroundColor, value: textColor, range: fullRange)
        }
        rendered.addAttribute(.paragraphStyle, value: paragraphStyle(
            lineSpacing: lineSpacing, paragraphSpacing: 0
        ), range: fullRange)
        if paragraphSpacing > 0 {
            let finalParagraphRange = (rendered.string as NSString).paragraphRange(
                for: NSRange(location: max(0, rendered.length - 1), length: 0)
            )
            rendered.addAttribute(
                .paragraphStyle,
                value: paragraphStyle(
                    lineSpacing: lineSpacing,
                    paragraphSpacing: paragraphSpacing
                ),
                range: finalParagraphRange
            )
        }
        applyBaseFont(baseFont, to: rendered, range: fullRange)
        applySyntheticWeight(
            fontName: fontName,
            resolvedFont: baseFont,
            weight: baseWeight,
            to: rendered,
            range: fullRange
        )
        applyInlinePresentationStyles(
            baseFont,
            to: rendered,
            range: fullRange
        )
        FullwidthParenthesisTypography.apply(to: rendered, fontName: fontName)
        MarkdownMathRendering.replaceTokens(math.tokens, in: rendered,
                                            fontSize: baseFont.pointSize, color: textColor)
        return rendered
    }

    private static func applySyntheticWeight(
        fontName: String?,
        resolvedFont: UIFont,
        weight: UIFont.Weight,
        to text: NSMutableAttributedString,
        range: NSRange
    ) {
        guard let strokeWidth = AppFontStore.syntheticStrokeWidth(
            postScriptName: fontName,
            resolvedFont: resolvedFont,
            weight: weight
        ) else { return }
        text.addAttribute(.strokeWidth, value: strokeWidth, range: range)
    }

    private static func paragraphStyle(
        lineSpacing: CGFloat,
        paragraphSpacing: CGFloat
    ) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = lineSpacing
        style.paragraphSpacing = max(0, paragraphSpacing - lineSpacing)
        style.lineBreakMode = .byWordWrapping
        return style
    }

    private static func applyBaseFont(
        _ baseFont: UIFont,
        to text: NSMutableAttributedString,
        range: NSRange
    ) {
        text.enumerateAttribute(.font, in: range) { value, subrange, _ in
            guard let existingFont = value as? UIFont else {
                text.addAttribute(.font, value: baseFont, range: subrange)
                return
            }
            let descriptor = baseFont.fontDescriptor.withSymbolicTraits(
                existingFont.fontDescriptor.symbolicTraits
            ) ?? baseFont.fontDescriptor
            text.addAttribute(
                .font,
                value: UIFont(descriptor: descriptor, size: baseFont.pointSize),
                range: subrange
            )
        }
    }

    private static func applyInlinePresentationStyles(
        _ baseFont: UIFont,
        to text: NSMutableAttributedString,
        range: NSRange
    ) {
        let intentKey = NSAttributedString.Key("NSInlinePresentationIntent")
        var resolvedCodeRanges: [NSRange] = []
        text.enumerateAttribute(intentKey, in: range) { value, subrange, _ in
            guard let rawValue = inlinePresentationIntentRawValue(value) else { return }

            if rawValue & 4 != 0 {
                let weight: UIFont.Weight = rawValue & 2 != 0 ? .semibold : .regular
                applyInlineCodeStyle(
                    baseFont: baseFont,
                    weight: weight,
                    to: text,
                    range: subrange
                )
                resolvedCodeRanges.append(subrange)
            } else {
                let isBold = rawValue & 2 != 0
                let presentationFont = inlinePresentationFont(
                    baseFont: baseFont,
                    isItalic: rawValue & 1 != 0,
                    isBold: isBold
                )
                text.addAttribute(
                    .font,
                    value: presentationFont,
                    range: subrange
                )
            }

            if rawValue & 32 != 0 {
                text.addAttribute(
                    .strikethroughStyle,
                    value: NSUnderlineStyle.single.rawValue,
                    range: subrange
                )
            }
        }

        // Inline-code intent has already been translated into concrete UIKit
        // attributes. Leaving the semantic intent attached gives TextKit a
        // second chance to reinterpret the run and replace our glyph fonts.
        for codeRange in resolvedCodeRanges {
            text.removeAttribute(intentKey, range: codeRange)
            text.removeAttribute(.strokeWidth, range: codeRange)
        }
    }

    private static func applyInlineCodeStyle(
        baseFont: UIFont,
        weight: UIFont.Weight,
        to text: NSMutableAttributedString,
        range: NSRange
    ) {
        guard range.length > 0 else { return }
        let monospacedFont = UIFont.monospacedSystemFont(
            ofSize: baseFont.pointSize,
            weight: weight
        )

        text.addAttribute(.font, value: monospacedFont, range: range)

        // Resolve the actual glyph-bearing font instead of assigning another
        // system descriptor and relying on TextKit to perform a second
        // fallback. This produces PingFang for CJK and Apple Color Emoji for
        // emoji while preserving SF Mono for ASCII code.
        let source = text.string as NSString
        let coreTextBaseFont = monospacedFont as CTFont
        let upperBound = NSMaxRange(range)
        var cursor = range.location
        while cursor < upperBound {
            let composedRange = source.rangeOfComposedCharacterSequence(at: cursor)
            let clippedRange = NSIntersectionRange(composedRange, range)
            if clippedRange.location != NSNotFound,
               clippedRange.length > 0 {
                let fragment = source.substring(with: clippedRange)
                if fragment.unicodeScalars.contains(
                   where: { $0.value > 0x7F }
                ) {
                    let coreTextFragment = fragment as CFString
                    let resolvedFont = CTFontCreateForString(
                        coreTextBaseFont,
                        coreTextFragment,
                        CFRange(
                            location: 0,
                            length: CFStringGetLength(coreTextFragment)
                        )
                    ) as UIFont
                    text.addAttribute(.font, value: resolvedFont, range: clippedRange)
                }
            }

            let nextCursor = NSMaxRange(composedRange)
            guard nextCursor > cursor else { break }
            cursor = nextCursor
        }

        text.addAttribute(
            .moccaInlineCode,
            value: true,
            range: range
        )
    }

    private static func inlinePresentationFont(
        baseFont: UIFont,
        isItalic: Bool,
        isBold: Bool
    ) -> UIFont {
        var descriptor = baseFont.fontDescriptor

        if isBold {
            var traits = descriptor.symbolicTraits
            traits.insert(.traitBold)
            descriptor = descriptor.withSymbolicTraits(traits) ?? descriptor
        }

        if isItalic {
            if baseFont.fontDescriptor.symbolicTraits.contains(.traitItalic) {
                var traits = descriptor.symbolicTraits
                traits.insert(.traitItalic)
                descriptor = descriptor.withSymbolicTraits(traits) ?? descriptor
            } else {
                // CJK system fallbacks and many imported fonts do not provide
                // an italic face. A small synthetic oblique keeps Markdown
                // emphasis visible without changing the surrounding font.
                descriptor = descriptor.withMatrix(
                    CGAffineTransform(a: 1, b: 0, c: 0.20, d: 1, tx: 0, ty: 0)
                )
            }
        }

        return UIFont(descriptor: descriptor, size: baseFont.pointSize)
    }

    private static func inlinePresentationIntentRawValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let int = value as? Int { return int }
        return nil
    }

    private static func headingWeight(level: Int) -> UIFont.Weight {
        switch level {
        case 1: .bold
        case 2, 3: .semibold
        default: .medium
        }
    }
}

private struct MarkdownTextBlock: View {
    let text: String
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let isUserMessage: Bool
    let allowsTextSelection: Bool
    var foregroundColor: Color = .primary
    var fontName: String?
    var usesCache = true

    private var attributedText: AttributedString {
        usesCache
            ? MarkdownRenderCache.attributedText(for: text)
            : MarkdownRenderCache.makeAttributedText(for: text)
    }

    var body: some View {
        Text(attributedText)
            .font(
                AppFontStore.swiftUIFont(
                    postScriptName: fontName,
                    size: fontSize,
                    fixedCustomSize: isUserMessage
                )
            )
            .lineSpacing(lineSpacing)
            .foregroundStyle(foregroundColor)
            .tint(isUserMessage ? .primary : .accentColor)
            .controlledTextSelection(allowsTextSelection)
    }
}

private struct MarkdownHeadingBlock: View {
    let level: Int
    let text: String
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let isUserMessage: Bool
    let allowsTextSelection: Bool
    let foregroundColor: Color
    let fontName: String?
    let usesCache: Bool

    private var headingSize: CGFloat {
        let legacyBaseSize: CGFloat
        switch level {
        case 1: legacyBaseSize = 26
        case 2: legacyBaseSize = 22
        case 3: legacyBaseSize = 20
        case 4: legacyBaseSize = 16
        case 5: legacyBaseSize = 15
        default: legacyBaseSize = 14
        }
        return legacyBaseSize * (fontSize / 15.7)
    }

    private var attributedText: AttributedString {
        usesCache
            ? MarkdownRenderCache.attributedText(for: text)
            : MarkdownRenderCache.makeAttributedText(for: text)
    }

    private var headingWeight: Font.Weight {
        switch level {
        case 1: .bold
        case 2, 3: .semibold
        default: .medium
        }
    }

    var body: some View {
        Text(attributedText)
            .font(
                AppFontStore.swiftUIFont(
                    postScriptName: fontName,
                    size: headingSize,
                    weight: headingWeight,
                    fixedCustomSize: isUserMessage
                )
            )
            .lineSpacing(lineSpacing)
            .foregroundStyle(foregroundColor)
            .tint(isUserMessage ? .primary : .accentColor)
            .controlledTextSelection(allowsTextSelection)
            .padding(.vertical, 2)
    }
}

private struct MarkdownListBlock: View {
    let entries: [MarkdownListEntry]
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let isUserMessage: Bool
    let allowsTextSelection: Bool
    let foregroundColor: Color
    let fontName: String?
    let usesCache: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Text(entry.marker)
                        .font(
                            AppFontStore.swiftUIFont(
                                postScriptName: fontName,
                                size: fontSize,
                                fixedCustomSize: isUserMessage
                            )
                        )
                        .foregroundStyle(foregroundColor)
                        .frame(minWidth: entry.isOrdered ? 23 : 12, alignment: .trailing)

                    VStack(alignment: .leading, spacing: 6) {
                        MarkdownTextBlock(
                            text: entry.content,
                            fontSize: fontSize,
                            lineSpacing: lineSpacing,
                            isUserMessage: isUserMessage,
                            allowsTextSelection: allowsTextSelection,
                            foregroundColor: foregroundColor,
                            fontName: fontName,
                            usesCache: usesCache
                        )
                    }
                }
                .padding(.leading, CGFloat(entry.depth) * fontSize)
            }
        }
    }
}

private struct MarkdownContainerStyle: ViewModifier {
    let layout: MarkdownBlockLayout
    let fontSize: CGFloat
    let fontName: String?

    @ViewBuilder func body(content: Content) -> some View {
        if layout.quoteDepth == 0 && layout.parentMarker == nil {
            content
        } else {
            let font = AppFontStore.uiFont(postScriptName: fontName, size: fontSize)
            let indent = UnifiedSelectableProseBuilder.leadingIndent(layout, font: font)
            content
                .padding(.leading, layout.quoteDepth > 0 ? 13 : 0)
                .overlay(alignment: .leading) {
                    if layout.quoteDepth > 0 {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.secondary.opacity(0.36))
                            .frame(width: 3)
                            .padding(.vertical, 2)
                    }
                }
                .padding(.leading, indent)
        }
    }
}

private struct MarkdownHorizontalRule: View {
    var body: some View {
        Rectangle()
            .fill(
                Color(
                    uiColor: UIColor { traits in
                        if traits.userInterfaceStyle == .dark {
                            return UIColor(
                                red: 69 / 255,
                                green: 70 / 255,
                                blue: 79 / 255,
                                alpha: 0.40
                            )
                        }
                        return UIColor(
                            red: 198 / 255,
                            green: 198 / 255,
                            blue: 208 / 255,
                            alpha: 0.40
                        )
                    }
                )
            )
            .frame(height: 1)
            .padding(.vertical, MarkdownReadingRhythm.horizontalRuleVerticalSpacing)
    }
}

// Growing streams usually leave previous cells unchanged. Reuse their
// SwiftUI text even if the shared image cache has evicted older formulas.
private struct MarkdownTableCellText: View, Equatable {
    let source: String
    let assistantColors: AssistantTextColors?
    let width: CGFloat
    let tableFontSize: CGFloat
    let usesCache: Bool

    // Keep the original SwiftUI text path for ordinary cells and inline code.
    // Parse Markdown around protected markers so emphasis, links and the
    // copy/share source stay intact even when SwiftMath rejects a formula.
    var body: Text {
        func text(_ value: String) -> AttributedString {
            let parse = usesCache ? MarkdownRenderCache.attributedText(for:) : MarkdownRenderCache.makeAttributedText(for:)
            return assistantColors?.rendered(value, parse: parse) ?? parse(value)
        }
        guard MarkdownMathSyntax.mayContainMath(source) else { return Text(text(source)) }
        let math = MarkdownMathSyntax.prepare(source)
        guard !math.tokens.isEmpty else { return Text(text(source)) }
        guard math.tokens.count <= 64 else { return Text(verbatim: source) }
        func formula(_ token: MarkdownMathSyntax.Token) -> Text {
            guard let item = MarkdownMathRendering.tableImage(
                token, fontSize: tableFontSize, availableWidth: width
            ) else { return Text(verbatim: token.source) }
            // UIKit can change appearance without rebuilding this row.
            return Text(Image(uiImage: item.image).renderingMode(.template))
                .baselineOffset(-item.descent)
        }
        if math.tokens.count == 1, let token = math.tokens.first, token.source == source {
            return formula(token).accessibilityLabel(Text(verbatim: source))
        }
        let content = text(math.markdown)
        var remainder = content[content.startIndex...]
        var result = Text(verbatim: "")
        for token in math.tokens {
            guard let range = remainder.range(of: token.marker) else { return Text(verbatim: source) }
            if range.lowerBound != remainder.startIndex {
                let prefix = Text(AttributedString(remainder[..<range.lowerBound]))
                result = Text("\(result)\(prefix)")
            }
            result = Text("\(result)\(formula(token))")
            remainder = remainder[range.upperBound...]
        }
        if !remainder.characters.isEmpty {
            let suffix = Text(AttributedString(remainder))
            result = Text("\(result)\(suffix)")
        }
        return result.accessibilityLabel(Text(verbatim: assistantColors == nil ? source : AssistantTextColors.plain(source)))
    }
}

private struct MarkdownTableBlock: View {
    let table: MarkdownTableContent
    var assistantColors: AssistantTextColors? = nil
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let allowsTextSelection: Bool
    let fontName: String?
    let usesCache: Bool

    private static let headerBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.18, alpha: 1)
            : UIColor(white: 0.94, alpha: 1)
    }

    private static let evenRowBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.10, alpha: 1)
            : UIColor(white: 1.00, alpha: 1)
    }

    private static let oddRowBackground = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.14, alpha: 1)
            : UIColor(red: 250 / 255, green: 250 / 255, blue: 251 / 255, alpha: 1)
    }

    private static let separator = UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(white: 0.30, alpha: 1)
            : UIColor(white: 0.84, alpha: 1)
    }

    private var tableFontSize: CGFloat {
        min(max(fontSize - 1.5, 13), 18)
    }

    private var measuredColumnWidths: [CGFloat] {
        let horizontalPadding: CGFloat = 28
        let maximumColumnWidth: CGFloat = 260
        let baseFont = AppFontStore.uiFont(
            postScriptName: fontName,
            size: tableFontSize
        )
        let headerFont = AppFontStore.uiFont(
            postScriptName: fontName,
            size: tableFontSize,
            weight: .semibold
        )
        let measure = { [self] in
            table.header.indices.map { columnIndex in
                var widest = measuredWidth(table.header[columnIndex], font: headerFont)
                for row in table.rows where columnIndex < row.count {
                    // Later cells cannot widen a column already at the display cap.
                    if ceil(widest) + horizontalPadding >= maximumColumnWidth { break }
                    widest = max(widest, measuredWidth(row[columnIndex], font: baseFont))
                }
                return min(max(ceil(widest) + horizontalPadding, 96), maximumColumnWidth)
            }
        }
        guard usesCache, table.rows.count >= 24 else { return measure() }
        return SettledMarkdownPreparationCache.shared.columnWidths(
            for: .init(font: baseFont, headerFont: headerFont, table: table, assistant: assistantColors != nil), make: measure
        )
    }

    var body: some View {
        let columnWidths = measuredColumnWidths
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(horizontalSpacing: 0.5, verticalSpacing: 0.5) {
                GridRow(alignment: .top) {
                    ForEach(Array(table.header.indices), id: \.self) { columnIndex in
                        cell(
                            table.header[columnIndex],
                            columnIndex: columnIndex,
                            columnWidth: columnWidths[columnIndex],
                            rowIndex: nil,
                            isHeader: true
                        )
                    }
                }
                .font(
                    AppFontStore.swiftUIFont(
                        postScriptName: fontName,
                        size: tableFontSize,
                        weight: .semibold
                    )
                )

                ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIndex, row in
                    GridRow(alignment: .top) {
                        ForEach(Array(table.header.indices), id: \.self) { columnIndex in
                            cell(
                                columnIndex < row.count ? row[columnIndex] : "",
                                columnIndex: columnIndex,
                                columnWidth: columnWidths[columnIndex],
                                rowIndex: rowIndex,
                                isHeader: false
                            )
                        }
                    }
                }
            }
            // All cells share these text settings. Apply them once to the
            // table, with only the header row overriding the font weight.
            .font(AppFontStore.swiftUIFont(postScriptName: fontName, size: tableFontSize))
            .lineSpacing(lineSpacing)
            .lineLimit(nil)
            .foregroundStyle(Color(uiColor: .label))
            .tint(Color(uiColor: .link))
            // Keep flexible cells at their natural row heights on the non-scrolling axis.
            .fixedSize(horizontal: false, vertical: true)
            .padding(0.5)
            .background(Color(uiColor: Self.separator))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Color(uiColor: Self.separator), lineWidth: 0.5)
            }
            .background(DrawerHorizontalScrollProbe())
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.lookup("Markdown 表格"))
    }

    private func cell(
        _ source: String,
        columnIndex: Int,
        columnWidth: CGFloat,
        rowIndex: Int?,
        isHeader: Bool
    ) -> some View {
        let alignment = table.alignments[columnIndex]
        let contentWidth = max(56, columnWidth - 24)

        return MarkdownTableCellText(
            source: source,
            assistantColors: assistantColors.map { AssistantTextColors(enabled: $0.enabled, streaming: $0.streaming) },
            width: contentWidth, tableFontSize: tableFontSize, usesCache: usesCache
        )
            .equatable()
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(textAlignment(for: alignment))
            // A table cell is the visible interaction unit. Keep its menu tied
            // to the complete source text instead of presenting a selection
            // menu without a visible selection range.
            .tableCellActions(assistantColors == nil ? source : AssistantTextColors.plain(source), enabled: allowsTextSelection)
            .frame(width: contentWidth, alignment: viewAlignment(for: alignment))
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxHeight: .infinity, alignment: viewAlignment(for: alignment))
            .background(cellBackground(rowIndex: rowIndex, isHeader: isHeader))
    }

    private func measuredWidth(_ source: String, font: UIFont) -> CGFloat {
        ((assistantColors == nil ? source : AssistantTextColors.plain(source)) as NSString).boundingRect(
            with: CGSize(width: 10_000, height: 10_000),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        ).width
    }

    private func viewAlignment(for alignment: MarkdownTableColumnAlignment) -> Alignment {
        switch alignment {
        case .leading: .topLeading
        case .center: .top
        case .trailing: .topTrailing
        }
    }

    private func textAlignment(for alignment: MarkdownTableColumnAlignment) -> TextAlignment {
        switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private func cellBackground(rowIndex: Int?, isHeader: Bool) -> Color {
        if isHeader {
            return Color(uiColor: Self.headerBackground)
        }
        return Color(
            uiColor: (rowIndex ?? 0).isMultiple(of: 2)
                ? Self.evenRowBackground
                : Self.oddRowBackground
        )
    }
}

private struct MarkdownCodeBlockPalette {
    let headerBackground: UIColor
    let bodyBackground: UIColor
    let primaryText: UIColor
    let secondaryText: UIColor
    let separator: UIColor

    init(appearance: CodeBlockAppearance) {
        switch appearance {
        case .system:
            headerBackground = .tertiarySystemBackground
            bodyBackground = .secondarySystemBackground
            primaryText = .label
            secondaryText = .secondaryLabel
            separator = .separator
        case .light:
            headerBackground = UIColor(white: 0.96, alpha: 1)
            bodyBackground = .white
            primaryText = UIColor(white: 0.08, alpha: 1)
            secondaryText = UIColor(white: 0.38, alpha: 1)
            separator = UIColor(white: 0.82, alpha: 1)
        case .dark:
            headerBackground = UIColor(white: 0.14, alpha: 1)
            bodyBackground = UIColor(white: 0.07, alpha: 1)
            primaryText = UIColor(white: 0.94, alpha: 1)
            secondaryText = UIColor(white: 0.68, alpha: 1)
            separator = UIColor(white: 0.28, alpha: 1)
        }
    }
}

private struct MarkdownCodeBlock: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.messageInlineActionAdmission) private var actionAdmission
    let blockID: Int
    let language: String
    let code: String
    let isStreaming: Bool
    let fontSize: CGFloat
    let htmlRunnerEnabled: Bool
    let htmlRunnerAllowCurrentChat: Bool
    let htmlRunnerConversationID: UUID?
    let autoCollapse: Bool
    let collapsedLineLimit: Int
    let appearance: CodeBlockAppearance
    let allowsTextSelection: Bool
    let contentMutationContext: MessageContentMutationContext?

    @State private var didCopy = false
    @State private var standaloneDisclosureState = CodeBlockDisclosureState()
    @State private var isHTMLPreviewPresented = false

    private var disclosureState: CodeBlockDisclosureState {
        guard let contentMutationContext else { return standaloneDisclosureState }
        return contentMutationContext.state(contentMutationContext.scope, blockID)
    }

    private var displayLanguage: String {
        let cleaned = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "plaintext" : cleaned
    }

    private var displayCode: String {
        // The parser already removes the fence lines. Remaining blank lines
        // belong to the example and must survive both presentation and copying.
        code
    }

    private var isRunnableHTML: Bool {
        guard htmlRunnerEnabled, !isStreaming else { return false }
        let normalized = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized == "html" || normalized == "htm"
    }

    private var collapsedLineCount: Int {
        max(1, collapsedLineLimit)
    }

    private var exceedsCollapsedLineCount: Bool {
        displayCode.split(separator: "\n", maxSplits: collapsedLineCount, omittingEmptySubsequences: false).count > collapsedLineCount
    }

    private var isEffectivelyExpanded: Bool {
        if let manualExpansion = disclosureState.manualExpansion {
            return manualExpansion
        }
        guard autoCollapse else { return true }
        return !exceedsCollapsedLineCount
    }

    private var visibleCode: String {
        let source = displayCode.isEmpty && isStreaming ? " " : displayCode
        guard !isEffectivelyExpanded else { return source }
        return CodeBlockPreview.text(source, lineLimit: collapsedLineCount)
    }

    private var palette: MarkdownCodeBlockPalette {
        MarkdownCodeBlockPalette(appearance: appearance)
    }

    private var syntaxTheme: CodeSyntaxTheme {
        switch appearance {
        case .light: .light
        case .dark: .dark
        case .system: colorScheme == .dark ? .dark : .light
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    toggleDisclosure(from: .header)
                } label: {
                    HStack(spacing: 4) {
                        Text(displayLanguage)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .foregroundStyle(Color(uiColor: palette.secondaryText))

                        if !isEffectivelyExpanded {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(Color(uiColor: palette.secondaryText).opacity(0.56))
                                .transition(.opacity)
                        }

                        if isStreaming {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Color(uiColor: palette.secondaryText))
                                .padding(.leading, 2)
                        }

                        Spacer(minLength: 8)
                    }
                    .frame(maxWidth: .infinity, minHeight: 42, alignment: .leading)
                    .contentShape(Rectangle())
                    .modifier(CodeDisclosureFeedback(generation: disclosureState.feedbackGeneration))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isEffectivelyExpanded ? L10n.lookup("收起代码") : L10n.lookup("展开代码"))

                if isRunnableHTML {
                    Button {
                        guard admitsControlAction else { return }
                        isHTMLPreviewPresented = true
                    } label: {
                        Image(systemName: "play.rectangle")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color(uiColor: palette.primaryText))
                    .accessibilityLabel(L10n.lookup("运行 HTML 预览"))
                }

                Button {
                    guard admitsControlAction else { return }
                    UIPasteboard.general.string = displayCode
                    withAnimation(.snappy(duration: 0.18)) {
                        didCopy = true
                    }
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(1.2))
                        withAnimation(.snappy(duration: 0.18)) {
                            didCopy = false
                        }
                    }
                } label: {
                    Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(uiColor: palette.primaryText))
                .accessibilityLabel(didCopy ? L10n.lookup("已复制代码") : L10n.lookup("复制代码"))
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .frame(height: 42)
            .background(Color(uiColor: palette.headerBackground))

            ScrollView(.horizontal, showsIndicators: true) {
                NativeSelectableCodeText(
                    text: visibleCode,
                    language: language,
                    syntaxTheme: syntaxTheme,
                    fontSize: fontSize,
                    lineSpacing: 3,
                    textColor: palette.primaryText,
                    allowsSelection: allowsTextSelection,
                    usesSharedMeasurementCache: !isStreaming
                )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .background(DrawerHorizontalScrollProbe())
            }
            .background(Color(uiColor: palette.bodyBackground))
            .transaction { transaction in
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
            .modifier(CodeDisclosureFeedback(generation: disclosureState.feedbackGeneration))

            if exceedsCollapsedLineCount {
                Rectangle()
                    .fill(Color(uiColor: palette.separator))
                    .frame(height: 0.5)

                Button {
                    toggleDisclosure(from: .footer)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isEffectivelyExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .bold))
                        Text(isEffectivelyExpanded ? L10n.lookup("收起代码") : L10n.lookup("展开代码"))
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(Color(uiColor: palette.secondaryText))
                    .frame(maxWidth: .infinity, minHeight: 36)
                    .contentShape(Rectangle())
                    .modifier(CodeDisclosureFeedback(generation: disclosureState.feedbackGeneration))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isEffectivelyExpanded ? L10n.lookup("从底部收起代码") : L10n.lookup("从底部展开代码"))
            }
        }
        .background {
            Color(uiColor: palette.bodyBackground)
            if contentMutationContext != nil,
               exceedsCollapsedLineCount {
                ChatContentMutationAnchorProbe(handle: disclosureState.anchor)
                if let requestID = disclosureState.layoutRequestID {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: CodeDisclosureLayoutPreferenceKey.self,
                            value: [requestID: proxy.frame(in: .named("chat-scroll"))]
                        )
                    }
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color(uiColor: palette.separator), lineWidth: 0.7)
        }
        .fullScreenCover(isPresented: $isHTMLPreviewPresented) {
            HTMLPreviewPage(
                html: displayCode,
                currentChatBridgeEnabled: htmlRunnerAllowCurrentChat,
                conversationID: htmlRunnerConversationID
            )
        }
        .preference(
            key: NativeChatStableStreamingBottomKey.self,
            value: isStreaming && isEffectivelyExpanded ? .code : nil
        )
    }

    @MainActor
    private var admitsControlAction: Bool {
        DrawerInlineActionTapGate.allowsAction && actionAdmission.allowsAction()
    }

    @MainActor
    private func toggleDisclosure(from edge: ChatContentMutationAnchorEdge) {
        guard admitsControlAction else { return }
        let state = disclosureState
        let targetExpanded = !(state.pendingExpansion ?? isEffectivelyExpanded)
        if exceedsCollapsedLineCount, let contentMutationContext {
            contentMutationContext.request(CodeDisclosureChange(
                scope: contentMutationContext.scope,
                blockID: blockID,
                state: state,
                expanded: targetExpanded,
                edge: edge
            ))
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { state.setExpanded(targetExpanded) }
        }
    }
}

/// A completed user disclosure pulses only opacity. Layout and stream batches
/// do not animate, and the existing text view is never duplicated for a fade.
private struct CodeDisclosureFeedback: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let generation: UInt64

    func body(content: Content) -> some View {
        content.phaseAnimator([1.0, 0.72, 1.0], trigger: generation) { content, opacity in
            content.opacity(reduceMotion ? 1 : opacity)
        } animation: { opacity in
            opacity == 1 && !reduceMotion ? .easeOut(duration: 0.14) : .linear(duration: 0)
        }
    }
}

private struct NativeSelectableCodeText: UIViewRepresentable {
    let text: String
    let language: String
    let syntaxTheme: CodeSyntaxTheme
    let fontSize: CGFloat
    let lineSpacing: CGFloat
    let textColor: UIColor
    let allowsSelection: Bool
    let usesSharedMeasurementCache: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> CodeViewportDocumentView {
        let document = CodeViewportDocumentView(frame: .zero)
        let textView = document.textView
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.contentInset = .zero
        textView.contentInsetAdjustmentBehavior = .never
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.lineBreakMode = .byClipping
        textView.textContainer.widthTracksTextView = false
        textView.adjustsFontForContentSizeCategory = false
        textView.dataDetectorTypes = []
        textView.clipsToBounds = true
        textView.setContentCompressionResistancePriority(.required, for: .horizontal)
        textView.setContentCompressionResistancePriority(.required, for: .vertical)
        textView.setContentHuggingPriority(.required, for: .horizontal)
        textView.setContentHuggingPriority(.required, for: .vertical)
        context.coordinator.syntaxColors.didApplyColors = { [weak document] in
            document?.invalidateTextLayout()
        }
        apply(to: textView, coordinator: context.coordinator)
        document.configure(size: context.coordinator.measuredSize, settled: usesSharedMeasurementCache, contentChanged: true)
        return document
    }

    func updateUIView(_ view: CodeViewportDocumentView, context: Context) {
        updateContent(in: view, coordinator: context.coordinator)
    }

    private func updateContent(in view: CodeViewportDocumentView, coordinator: Coordinator) {
        let document = view
        let textView = document.textView
        let previousRevision = coordinator.renderRevision
        apply(to: textView, coordinator: coordinator)
        document.configure(size: coordinator.measuredSize, settled: usesSharedMeasurementCache,
                            contentChanged: previousRevision != coordinator.renderRevision)
    }

    static func dismantleUIView(_ view: CodeViewportDocumentView, coordinator: Coordinator) {
        coordinator.syntaxColors.cancel()
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView view: CodeViewportDocumentView,
        context: Context
    ) -> CGSize? {
        updateContent(in: view, coordinator: context.coordinator)
        return context.coordinator.measuredSize
    }

    private func apply(to textView: UITextView, coordinator: Coordinator) {
        textView.isSelectable = allowsSelection
        let displayScale = max(1, textView.traitCollection.displayScale)
        let hasSameStyle = coordinator.fontSize == fontSize
            && coordinator.lineSpacing == lineSpacing
            && coordinator.displayScale == displayScale
            && coordinator.textColor?.isEqual(textColor) == true
        let hasSameContent = hasSameStyle
            && coordinator.text.map { (text as NSString).isEqual(to: $0) } == true
        defer {
            coordinator.syntaxColors.update(
                textView: textView, text: text, language: language,
                theme: syntaxTheme, isStreaming: !usesSharedMeasurementCache,
                baseColor: textColor
            )
        }
        let measurementStyleSignature = "\(fontSize)|\(lineSpacing)|\(displayScale)"
        if hasSameContent {
            if usesSharedMeasurementCache,
               !coordinator.usesSharedMeasurementCache {
                let cacheKey = codeMeasurementKey(
                    for: text,
                    styleSignature: measurementStyleSignature
                )
                if UnifiedTextMeasurementCache.code.value(for: cacheKey) == nil {
                    UnifiedTextMeasurementCache.code.insert(coordinator.measuredSize, for: cacheKey)
                }
            }
            coordinator.usesSharedMeasurementCache = usesSharedMeasurementCache
            return
        }

        coordinator.renderRevision &+= 1
        let renderMeasurementKey = usesSharedMeasurementCache
            ? codeMeasurementKey(for: text, styleSignature: measurementStyleSignature)
            : nil
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.monospacedSystemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: textColor,
            .paragraphStyle: paragraph,
        ]
        let attributedText = NSAttributedString(string: text, attributes: attributes)
        let measuredSize = measuredCodeSize(
            for: attributedText,
            cacheKey: renderMeasurementKey,
            displayScale: displayScale
        )
        let appendFrom = coordinator.text.flatMap { previous -> Int? in
            guard hasSameStyle,
                  coordinator.syntaxColors.matches(language: language, theme: syntaxTheme),
                  (text as NSString).range(of: previous, options: [.anchored, .literal]).location == 0,
                  (textView.textStorage.string as NSString).isEqual(to: previous) else { return nil }
            return (previous as NSString).length
        }
        coordinator.text = text
        coordinator.fontSize = fontSize
        coordinator.lineSpacing = lineSpacing
        coordinator.displayScale = displayScale
        coordinator.textColor = textColor
        coordinator.usesSharedMeasurementCache = usesSharedMeasurementCache
        coordinator.measuredSize = measuredSize
        textView.textContainer.size = CGSize(
            width: measuredSize.width,
            height: .greatestFiniteMagnitude
        )
        if let appendFrom {
            // Keep already displayed colors while the next streaming batch is
            // analyzed. Only the new suffix starts in the ordinary text color.
            textView.textStorage.append(NSAttributedString(
                string: (text as NSString).substring(from: appendFrom), attributes: attributes
            ))
        } else {
            coordinator.syntaxColors.resetColors()
            textView.attributedText = attributedText
        }
        textView.invalidateIntrinsicContentSize()
    }

    private func measuredCodeSize(
        for attributedText: @autoclosure () -> NSAttributedString,
        cacheKey: String?,
        displayScale: CGFloat
    ) -> CGSize {
        if let cacheKey,
           let cachedSize = UnifiedTextMeasurementCache.code.value(for: cacheKey) {
            return cachedSize
        }
        let bounds = Self.measuredCodeBounds(for: attributedText())
        let pixel = 1 / displayScale
        let measuredSize = CGSize(
            width: max(pixel, ceil(bounds.width * displayScale) / displayScale + pixel),
            height: max(pixel, ceil(bounds.height * displayScale) / displayScale + pixel)
        )
        if let cacheKey {
            UnifiedTextMeasurementCache.code.insert(measuredSize, for: cacheKey)
        }
        return measuredSize
    }

    private static func measuredCodeBounds(for text: NSAttributedString) -> CGRect {
        let constraint = CGSize(width: 1_000_000, height: CGFloat.greatestFiniteMagnitude)
        func bounds(_ value: NSAttributedString) -> CGRect {
            value.boundingRect(
                with: constraint,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            )
        }
        guard text.length > 0,
              let font = text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont else {
            return bounds(text)
        }
        // Code uses one font and paragraph style. Keep the original drawing
        // API and width cap, measuring existing paragraphs independently.
        // The final paragraph also needs the first paragraph's drawing context
        // to preserve whole-block trailing-whitespace measurement semantics.
        let source = text.string as NSString
        var start = 0
        var width: CGFloat = 0
        var height: CGFloat = 0
        var firstParagraph: NSAttributedString?
        var firstHeight: CGFloat = 0
        while start < source.length {
            var end = 0
            source.getParagraphStart(nil, end: &end, contentsEnd: nil,
                                     for: NSRange(location: start, length: 0))
            if start == 0, end == source.length { return bounds(text) }
            let paragraph = text.attributedSubstring(from: NSRange(location: start, length: end - start))
            let size: CGSize
            if end == source.length, let firstParagraph {
                let contextual = NSMutableAttributedString(attributedString: firstParagraph)
                contextual.append(paragraph)
                let combined = bounds(contextual).size
                size = CGSize(width: combined.width, height: combined.height - firstHeight + font.lineHeight)
            } else {
                size = bounds(paragraph).size
            }
            if start == 0 {
                firstParagraph = paragraph
                firstHeight = size.height
            }
            width = max(width, size.width)
            height += size.height
            // A retained paragraph terminator measures an extra empty line.
            // The next paragraph supplies that line; retain the original gap.
            if end < source.length { height -= font.lineHeight }
            start = end
        }
        return CGRect(x: 0, y: 0, width: width, height: height)
    }

    private func codeMeasurementKey(
        for text: String,
        styleSignature: String
    ) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return "\(Data(digest).base64EncodedString())|\(text.utf16.count)|\(styleSignature)"
    }

    @MainActor
    final class Coordinator {
        var renderRevision: UInt64 = 0
        let syntaxColors = CodeSyntaxTextStyler()
        var text: String?
        var fontSize: CGFloat?
        var lineSpacing: CGFloat?
        var displayScale: CGFloat?
        var textColor: UIColor?
        var usesSharedMeasurementCache = false
        var measuredSize = CGSize(width: 1, height: 1)
    }
}

private enum HTMLCurrentChatAuthorization {
    case undetermined
    case granted
    case denied
}

private struct HTMLBridgeRequest {
    let id: Int
    let method: String
}

@MainActor
private final class HTMLPreviewBridge: ObservableObject {
    weak var webView: WKWebView?

    func attach(to webView: WKWebView) {
        self.webView = webView
    }

    func resolve(requestID: Int, result: Any) {
        send(["id": requestID, "result": result])
    }

    func reject(requestID: Int, error: String) {
        send(["id": requestID, "error": error])
    }

    private func send(_ payload: [String: Any]) {
        guard let webView,
              JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        webView.evaluateJavaScript("window.__moccaResolve(\(json));", completionHandler: nil)
    }
}

private struct HTMLPreviewPage: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var model

    let html: String
    let currentChatBridgeEnabled: Bool
    let conversationID: UUID?

    @StateObject private var bridge = HTMLPreviewBridge()
    @State private var reloadID = UUID()
    @State private var currentChatAuthorization: HTMLCurrentChatAuthorization = .undetermined
    @State private var pendingCurrentChatRequestIDs: [Int] = []
    @State private var isShowingCurrentChatPermission = false

    var body: some View {
        NavigationStack {
            HTMLPreviewWebView(
                html: html,
                reloadID: reloadID,
                currentChatBridgeEnabled: currentChatBridgeEnabled,
                bridge: bridge,
                onBridgeRequest: handleBridgeRequest
            )
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(L10n.lookup("HTML 预览"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel(L10n.lookup("关闭 HTML 预览"))
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if currentChatBridgeEnabled {
                        Image(systemName: "lock.shield")
                            .foregroundStyle(.secondary)
                            .accessibilityLabel(L10n.lookup("聊天权限预览已限制外部资源加载"))
                    }

                    Button {
                        reloadID = UUID()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel(L10n.lookup("重新运行 HTML"))
                }
            }
        }
        .tint(Color(uiColor: model.themeActionUIColor))
        .alert(L10n.lookup("允许这个网页读取当前聊天？"), isPresented: $isShowingCurrentChatPermission) {
            Button(L10n.lookup("仅本次允许")) {
                currentChatAuthorization = .granted
                resolvePendingCurrentChatRequests()
            }
            Button(L10n.lookup("不允许"), role: .cancel) {
                currentChatAuthorization = .denied
                rejectPendingCurrentChatRequests()
            }
        } message: {
            Text(L10n.lookup("将提供最近最多 80 条用户与助手正文，每条最多 1200 字；不会提供思考链、工具数据、附件或密钥。已限制外部资源加载，但并非完全断网，请仅对你信任的网页授权。"))
        }
    }

    private func handleBridgeRequest(_ request: HTMLBridgeRequest) {
        guard request.method == "getCurrentChat" else {
            bridge.reject(requestID: request.id, error: L10n.lookup("不支持的 Mocca 桥接方法。"))
            return
        }
        guard currentChatBridgeEnabled else {
            bridge.reject(requestID: request.id, error: L10n.lookup("当前聊天读取权限未开启。"))
            return
        }
        guard conversationID != nil else {
            bridge.reject(requestID: request.id, error: L10n.lookup("找不到当前聊天。"))
            return
        }

        switch currentChatAuthorization {
        case .granted:
            resolveCurrentChatRequest(request.id)
        case .denied:
            bridge.reject(requestID: request.id, error: L10n.lookup("本次预览未获得当前聊天读取权限。"))
        case .undetermined:
            if !pendingCurrentChatRequestIDs.contains(request.id) {
                pendingCurrentChatRequestIDs.append(request.id)
            }
            isShowingCurrentChatPermission = true
        }
    }

    private func resolvePendingCurrentChatRequests() {
        let requestIDs = pendingCurrentChatRequestIDs
        pendingCurrentChatRequestIDs.removeAll()
        for requestID in requestIDs {
            resolveCurrentChatRequest(requestID)
        }
    }

    private func rejectPendingCurrentChatRequests() {
        let requestIDs = pendingCurrentChatRequestIDs
        pendingCurrentChatRequestIDs.removeAll()
        for requestID in requestIDs {
            bridge.reject(requestID: requestID, error: L10n.lookup("用户拒绝了当前聊天读取请求。"))
        }
    }

    private func resolveCurrentChatRequest(_ requestID: Int) {
        guard let conversationID else {
            bridge.reject(requestID: requestID, error: L10n.lookup("找不到当前聊天。"))
            return
        }
        let payload = model.searchableMessages(for: conversationID)
            .suffix(80)
            .map { message in
                [
                    "role": message.role.rawValue,
                    "content": limitedText(message.text, maxCharacters: 1_200),
                    "timestamp": message.createdAt.ISO8601Format()
                ]
            }
        bridge.resolve(requestID: requestID, result: Array(payload))
    }

    private func limitedText(_ text: String, maxCharacters: Int) -> String {
        guard text.count > maxCharacters else { return text }
        return String(text.prefix(maxCharacters)) + "…"
    }
}

private struct HTMLPreviewWebView: UIViewRepresentable {
    private static let bridgeHandlerName = "MoccaBridge"

    let html: String
    let reloadID: UUID
    let currentChatBridgeEnabled: Bool
    let bridge: HTMLPreviewBridge
    let onBridgeRequest: (HTMLBridgeRequest) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onBridgeRequest: onBridgeRequest,
            currentChatBridgeEnabled: currentChatBridgeEnabled
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        if currentChatBridgeEnabled {
            configuration.userContentController.add(
                context.coordinator,
                name: Self.bridgeHandlerName
            )
        }

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        webView.backgroundColor = .systemBackground
        webView.scrollView.backgroundColor = .systemBackground
        bridge.attach(to: webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onBridgeRequest = onBridgeRequest
        context.coordinator.currentChatBridgeEnabled = currentChatBridgeEnabled
        bridge.attach(to: webView)
        let signature = reloadID.uuidString
        guard context.coordinator.lastLoadSignature != signature else { return }
        context.coordinator.lastLoadSignature = signature
        context.coordinator.load(
            Self.sandboxedDocument(from: html, currentChatBridgeEnabled: currentChatBridgeEnabled),
            in: webView,
            signature: signature
        )
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.lastLoadSignature = ""
        coordinator.privateNetworkIsolationReady = false
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(
            forName: bridgeHandlerName
        )
        webView.navigationDelegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastLoadSignature = ""
        var onBridgeRequest: (HTMLBridgeRequest) -> Void
        var currentChatBridgeEnabled: Bool
        var privateNetworkIsolationReady = false

        func load(_ document: String, in webView: WKWebView, signature: String) {
            privateNetworkIsolationReady = false
            webView.stopLoading()
            guard currentChatBridgeEnabled else {
                webView.loadHTMLString(document, baseURL: nil)
                return
            }

            // Install the resource boundary before any untrusted HTML can execute.
            WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "MoccaPrivatePreviewNetworkV1",
                encodedContentRuleList: HTMLPreviewWebView.privateNetworkRules
            ) { [weak self, weak webView] rules, _ in
                guard let self, let webView,
                      self.lastLoadSignature == signature else { return }
                guard let rules else {
                    webView.loadHTMLString(L10n.lookup("<p>无法启用外部资源限制，请关闭预览后重试。</p>"), baseURL: nil)
                    return
                }
                webView.configuration.userContentController.removeAllContentRuleLists()
                webView.configuration.userContentController.add(rules)
                self.privateNetworkIsolationReady = true
                webView.loadHTMLString(document, baseURL: nil)
            }
        }

        init(
            onBridgeRequest: @escaping (HTMLBridgeRequest) -> Void,
            currentChatBridgeEnabled: Bool
        ) {
            self.onBridgeRequest = onBridgeRequest
            self.currentChatBridgeEnabled = currentChatBridgeEnabled
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            guard currentChatBridgeEnabled, privateNetworkIsolationReady,
                  message.frameInfo.isMainFrame,
                  message.name == HTMLPreviewWebView.bridgeHandlerName,
                  let raw = message.body as? String,
                  let data = raw.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = (object["id"] as? NSNumber)?.intValue,
                  let method = object["method"] as? String else {
                return
            }
            onBridgeRequest(HTMLBridgeRequest(id: id, method: method))
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(currentChatBridgeEnabled ? .cancel : .allow)
                return
            }

            let scheme = url.scheme?.lowercased() ?? ""
            if currentChatBridgeEnabled {
                // loadHTMLString and fragment links stay on about:blank. A data/blob
                // document could replace the protected page; those URLs remain usable
                // as images/media through the resource rules, not as navigation.
                let isPreviewDocument = url.absoluteString == "about:blank"
                    || url.absoluteString.hasPrefix("about:blank#")
                    // WebKit can percent-encode the fragment separator here.
                    || url.absoluteString.hasPrefix("about:blank%23")
                decisionHandler(isPreviewDocument && navigationAction.targetFrame?.isMainFrame == true
                    ? .allow : .cancel)
                return
            }

            if navigationAction.navigationType == .linkActivated,
               scheme == "http" || scheme == "https" {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }

            if navigationAction.targetFrame?.isMainFrame == true,
               scheme == "http" || scheme == "https" {
                decisionHandler(.cancel)
                return
            }

            if ["about", "data", "blob", "file", "http", "https"].contains(scheme) || scheme.isEmpty {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }

    private static let privateNetworkRules = """
    [
      {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}},
      {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}
    ]
    """

    private static let standardContentSecurityPolicy = "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval' https://cdn.jsdelivr.net https://unpkg.com https://cdnjs.cloudflare.com https://cdn.tailwindcss.com; style-src 'unsafe-inline' https://cdn.jsdelivr.net https://unpkg.com https://cdnjs.cloudflare.com https://fonts.googleapis.com; font-src data: https://fonts.gstatic.com https://cdn.jsdelivr.net https://cdnjs.cloudflare.com; img-src data: blob: https:; media-src data: blob: https:; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"

    private static let privateContentSecurityPolicy = "default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval'; style-src 'unsafe-inline'; font-src data:; img-src data: blob:; media-src data: blob:; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"

    private static let currentChatBridgeScript = """
    <script>
    (function(){
      const pending = new Map();
      let sequence = 1;
      window.__moccaResolve = function(message) {
        const item = pending.get(message.id);
        if (!item) return;
        pending.delete(message.id);
        if (message.error) item.reject(new Error(message.error));
        else item.resolve(message.result);
      };
      function call(method) {
        const id = sequence++;
        return new Promise(function(resolve, reject) {
          pending.set(id, { resolve: resolve, reject: reject });
          window.webkit.messageHandlers.MoccaBridge.postMessage(JSON.stringify({
            id: id,
            method: method
          }));
        });
      }
      Object.defineProperty(window, 'mocca', {
        value: Object.freeze({
          getCurrentChat: function(){ return call('getCurrentChat'); }
        }),
        writable: false,
        configurable: false
      });
    })();
    </script>
    """

    private static func injectedHead(currentChatBridgeEnabled: Bool) -> String {
        let policy = currentChatBridgeEnabled
            ? privateContentSecurityPolicy
            : standardContentSecurityPolicy
        let bridgeScript = currentChatBridgeEnabled ? currentChatBridgeScript : ""
        return """
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta http-equiv="Content-Security-Policy" content="\(policy)">
        <style>
          :root { color-scheme: light dark; }
          html, body { min-height: 100%; margin: 0; }
          body { overflow-wrap: anywhere; font-family: -apple-system, BlinkMacSystemFont, sans-serif; }
          img, video, canvas, svg { max-width: 100%; }
        </style>
        \(bridgeScript)
        """
    }

    private static func sandboxedDocument(
        from source: String,
        currentChatBridgeEnabled: Bool
    ) -> String {
        // Let WebKit parse the original document. A trusted prefix reaches the
        // parser before source comments, scripts or resources can swallow the CSP.
        return """
        <!doctype html>
        \(injectedHead(currentChatBridgeEnabled: currentChatBridgeEnabled))
        \(source)
        """
    }
}

// Only immutable preparation crosses the streaming/settled boundary. The native
// view owns its own layout and validates the final revision separately.
@MainActor
private final class CompletionProsePreparationCache: NSObject {
    static let shared = CompletionProsePreparationCache()

    struct Key: Equatable {
        let blocks: [MarkdownRenderBlock]
        let plainText: String?
        let assistantColors: AssistantTextColors?
        let fontSize: CGFloat
        let lineSpacing: CGFloat
        let listItemSpacing: CGFloat
        let blockSpacingScale: CGFloat
        let textColor: UIColor
        let largeHeadingColor: UIColor?
        let smallHeadingColor: UIColor?
        let fontName: String?
    }

    private var entries: [(key: Key, text: NSAttributedString, weight: Int)] = []
    private let maximumTextWeight = 65_536

    override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(removeAll),
            name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    @objc func removeAll() { entries.removeAll() }

    func text(for key: Key, sourceWeight: Int, make: () -> NSAttributedString) -> NSAttributedString {
        if let entry = entries.first(where: { $0.key == key }) { return entry.text }
        let text = make()
        let weight = sourceWeight + text.length
        guard weight <= maximumTextWeight else { return text }
        var containsAttachment = false
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, stop in
            if value != nil { containsAttachment = true; stop.pointee = true }
        }
        guard !containsAttachment else { return text }
        let prepared = NSAttributedString(attributedString: text)
        while entries.count >= 2 || entries.reduce(weight, { $0 + $1.weight }) > maximumTextWeight {
            entries.removeFirst()
        }
        entries.append((key, prepared, weight))
        return prepared
    }
}

private enum MarkdownRenderCache {
    nonisolated(unsafe) private static let blockCache: NSCache<NSString, MarkdownBlockCacheEntry> = {
        let cache = NSCache<NSString, MarkdownBlockCacheEntry>()
        cache.countLimit = 1_000
        cache.totalCostLimit = 16_000_000
        return cache
    }()

    nonisolated(unsafe) private static let attributedCache: NSCache<NSString, MarkdownAttributedCacheEntry> = {
        let cache = NSCache<NSString, MarkdownAttributedCacheEntry>()
        cache.countLimit = 2_000
        cache.totalCostLimit = 24_000_000
        return cache
    }()

    // Never put intermediate generations in the completed-message cache.
    static func streamingBlocks(for source: String, stream: MarkdownDocumentParser.Stream,
                                preview: Bool) -> [MarkdownRenderBlock] {
        guard !source.isEmpty else { return [] }
        var blocks = stream.blocks(in: source, previewListStart: preview) ?? [.init(id: 0, kind: .text(source))]
        if preview { StreamingEmphasisPreview.apply(to: &blocks, source: source) }
        return blocks
    }

    static func blocks(for source: String) -> [MarkdownRenderBlock] {
        guard !source.isEmpty else { return [] }
        let key = source as NSString
        if let cached = blockCache.object(forKey: key) { return cached.blocks }
        let parsed = MarkdownDocumentParser.blocks(in: source) ?? [.init(id: 0, kind: .text(source))]
        blockCache.setObject(
            MarkdownBlockCacheEntry(blocks: parsed),
            forKey: key,
            cost: max(1, source.utf16.count + parsed.count * 24)
        )
        return parsed
    }

    static func attributedText(for source: String) -> AttributedString {
        let key = source as NSString
        if let cached = attributedCache.object(forKey: key) {
            return cached.text
        }
        let parsed = makeAttributedText(for: source)
        attributedCache.setObject(
            MarkdownAttributedCacheEntry(text: parsed),
            forKey: key,
            cost: max(1, source.utf16.count)
        )
        return parsed
    }

    static func makeAttributedText(for source: String) -> AttributedString {
        // The inline-only API deliberately ignores block boundaries. Keep the
        // original whitespace, but never let delimiters pair across paragraphs.
        // Atomic line endings prevent one CRLF from being read as a blank line.
        guard source.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D }),
              source.utf8.contains(where: {
                  $0 == 0x60 || $0 == 0x2A || $0 == 0x5F || $0 == 0x5B || $0 == 0x7E || $0 == 0x3C
              }) else {
            return makeInlineAttributedText(for: source)
        }
        let boundaries = paragraphBoundaryExpression.matches(
            in: source, range: NSRange(source.startIndex..., in: source)
        )
        guard !boundaries.isEmpty else { return makeInlineAttributedText(for: source) }
        var result = AttributedString()
        var start = source.startIndex
        for boundary in boundaries {
            guard let range = Range(boundary.range, in: source) else { continue }
            // Completed paragraphs are immutable during normal token append.
            // Reuse their existing bounded inline cache; only the active tail
            // needs reparsing as it grows.
            result.append(attributedText(for: String(source[start..<range.lowerBound])))
            result.append(AttributedString(String(source[range])))
            start = range.upperBound
        }
        result.append(makeInlineAttributedText(for: String(source[start...])))
        return result
    }

    private static let paragraphBoundaryExpression = try! NSRegularExpression(
        pattern: #"(?>\r\n|\r|\n)[ \t]*(?>\r\n|\r|\n)(?:[ \t]*(?>\r\n|\r|\n))*"#
    )

    private static func makeInlineAttributedText(for source: String) -> AttributedString {
        do {
            let compatibleSource = sourceWithInlineCompatibilityRepairs(source)
            let parsed = try AttributedString(
                markdown: compatibleSource.markdown,
                options: AttributedString.MarkdownParsingOptions(
                    interpretedSyntax: .inlineOnlyPreservingWhitespace
                )
            )
            if let marker = compatibleSource.insertedMarker {
                // Copy attributed slices in one forward pass. Repeatedly
                // searching from the beginning makes marker-heavy text quadratic.
                var clean = AttributedString()
                var start = parsed.startIndex
                for index in parsed.characters.indices where parsed.characters[index] == marker {
                    clean.append(AttributedString(parsed[start..<index]))
                    start = parsed.characters.index(after: index)
                }
                clean.append(AttributedString(parsed[start..<parsed.endIndex]))
                return clean
            }
            return parsed
        } catch {
            return AttributedString(source)
        }
    }

    private static func sourceWithInlineCompatibilityRepairs(
        _ source: String
    ) -> (markdown: String, insertedMarker: Character?) {
        let stars = source.utf8.contains(42)
        let possibleFace = (stars || source.utf8.contains(96) || source.utf8.contains(95))
            && (source.contains("(") || source.contains("（"))
        guard stars || possibleFace else { return (source, nil) }
        let characters = Array(source)
        var literal = possibleFace ? MarkdownKaomoji.punctuation(in: characters) : []
        guard stars || !literal.isEmpty else { return (source, nil) }
        // A face must not pair with a later code delimiter. Real enclosing code
        // still wins, and its source must remain byte-for-byte intact.
        var probe = characters
        for i in literal where characters[i] == "`" { probe[i] = " " }
        let code = inlineCodeMask(in: literal.isEmpty ? source : String(probe), characters: probe)
        if stars { literal.formUnion(kaomojiStarOffsets(in: characters, code: code)) }
        let markerCandidates: [Character] = ["\u{F0000}", "\u{F0001}", "\u{F0002}"]
        let marker = stars ? markerCandidates.first { !source.contains($0) } : nil
        let markerOffsets = marker.map {
            strongRepairOffsets(in: characters, code: code, marker: $0)
        } ?? []
        guard !literal.isEmpty || !markerOffsets.isEmpty else { return (source, nil) }

        var result = ""
        result.reserveCapacity(source.utf8.count)
        for (offset, character) in characters.enumerated() {
            if markerOffsets.contains(offset), let marker { result.append(marker) }
            if literal.contains(offset), !code[offset],
               !isEscaped(characters, at: offset) || literal.contains(offset - 1) {
                result.append("\\")
            }
            result.append(character)
        }
        return (result, markerOffsets.isEmpty ? nil : marker)
    }

    private static func inlineCodeMask(in source: String, characters: [Character]) -> [Bool] {
        // Delimiters use ASCII bytes, not grapheme clusters: combining marks can
        // share a Character with a tick without becoming part of its delimiter.
        var mask = Array(repeating: false, count: characters.count)
        guard source.utf8.contains(0x60) else { return mask }
        let bytes = Array(source.utf8)
        var runs: [(range: Range<Int>, openerStart: Int)] = []
        var index = 0
        var slashCount = 0
        while index < bytes.count {
            guard bytes[index] == 0x60 else {
                slashCount = bytes[index] == 0x5C ? slashCount + 1 : 0
                index += 1
                continue
            }
            let start = index
            repeat { index += 1 } while index < bytes.count && bytes[index] == 0x60
            runs.append((start..<index, start + (slashCount.isMultiple(of: 2) ? 0 : 1)))
            slashCount = 0
        }

        // Index the next equal-length run once. Inside code, even a backslash
        // before a closing backtick is literal. Outside code it can escape the
        // first backtick of a run, leaving the remaining ticks as an opener.
        var nextRunByLength: [Int: Int] = [:]
        var closingEnds = Array<Int?>(repeating: nil, count: runs.count)
        for offset in runs.indices.reversed() {
            let run = runs[offset]
            closingEnds[offset] = nextRunByLength[run.range.upperBound - run.openerStart]
            nextRunByLength[run.range.count] = run.range.upperBound
        }
        var spans: [Range<Int>] = []
        var consumedEnd = 0
        for (offset, run) in runs.enumerated() where run.range.lowerBound >= consumedEnd {
            guard let end = closingEnds[offset] else { continue }
            spans.append(run.openerStart..<end)
            consumedEnd = end
        }

        // Map disjoint byte spans back to the shared character repair buffer.
        var spanIndex = 0
        var byteOffset = 0
        for (offset, character) in characters.enumerated() {
            let end = byteOffset + character.utf8.count
            while spanIndex < spans.count, spans[spanIndex].upperBound <= byteOffset { spanIndex += 1 }
            mask[offset] = spanIndex < spans.count && spans[spanIndex].lowerBound < end
            byteOffset = end
        }
        return mask
    }

    private static func kaomojiStarOffsets(in characters: [Character], code: [Bool]) -> Set<Int> {
        var offsets = Set<Int>()
        var open = 0
        while open + 3 < characters.count {
            guard characters[open] == "(", characters[open + 1] == "*",
                  characters[open + 2] != "*",
                  !code[open], !code[open + 2], !isLineBreak(characters[open + 2]) else {
                open += 1
                continue
            }
            var close = open + 3
            var containsSymbol = containsKaomojiSymbol(characters[open + 2])
            while close + 1 < characters.count,
                  !code[close], !isLineBreak(characters[close]),
                  !(characters[close] == "*" && characters[close - 1] != "*" && characters[close + 1] == ")") {
                containsSymbol = containsSymbol || containsKaomojiSymbol(characters[close])
                close += 1
            }
            if close + 1 < characters.count, !code[close], !isLineBreak(characters[close]),
               characters[close] == "*", characters[close + 1] == ")", containsSymbol {
                offsets.insert(open + 1)
                offsets.insert(close)
            }
            // Whether matched or stopped at a code/line/end boundary, the
            // already searched prefix has no closer for any nested opener.
            open = close + 1
        }
        return offsets
    }

    private static func strongRepairOffsets(
        in characters: [Character], code: [Bool], marker: Character
    ) -> Set<Int> {
        guard characters.count >= 7 else { return [] }
        var delimiters: [Int] = []
        var insertionOffsets = Set<Int>()
        var hasLaterCloserOnLine = false
        // A reverse pass replaces a separate suffix search for every opener.
        for index in characters.indices.reversed() {
            if isLineBreak(characters[index]) { hasLaterCloserOnLine = false }
            guard !code[index], index + 1 < characters.count,
                  characters[index] == "*", characters[index + 1] == "*",
                  (index == 0 || characters[index - 1] != "*"),
                  (index + 2 == characters.count || characters[index + 2] != "*"),
                  !isEscaped(characters, at: index) else { continue }
            delimiters.append(index)
            if hasLaterCloserOnLine, index > 0, index + 2 < characters.count,
               !isMarkdownWhitespace(characters[index - 1]),
               !isMarkdownPunctuation(characters[index - 1]),
               isSupportedStrongOpeningPunctuation(characters[index + 2]) {
                // CommonMark leaves 中文**“强调”** literal. A temporary marker
                // supplies the missing boundary, then is removed after parsing.
                insertionOffsets.insert(index + 2)
            }
            if index > 0, !isMarkdownWhitespace(characters[index - 1]) {
                hasLaterCloserOnLine = true
            }
        }

        var unmatchedStrongOpeners: [Int] = []
        for index in delimiters.reversed() {
            let previous = index > 0 ? characters[index - 1] : nil
            let next = insertionOffsets.contains(index + 2)
                ? marker : (index + 2 < characters.count ? characters[index + 2] : nil)
            let canOpen = strongDelimiterCanOpen(previous: previous, next: next)
            let canClose = strongDelimiterCanClose(previous: previous, next: next)
            if canClose, !unmatchedStrongOpeners.isEmpty {
                unmatchedStrongOpeners.removeLast()
            } else if canOpen,
                      (isLineLeadingDelimiter(in: characters, at: index)
                        || isCJKPunctuationCloserBoundary(previous: previous, next: next)),
                      let opener = unmatchedStrongOpeners.last,
                      opener + 2 < index {
                // An opener always has non-whitespace content immediately after
                // it. Models sometimes put its closer on the next line, or
                // between CJK closing punctuation and an emoji/suffix.
                insertionOffsets.insert(index)
                unmatchedStrongOpeners.removeLast()
            } else if canOpen {
                unmatchedStrongOpeners.append(index)
            }
        }
        return insertionOffsets
    }

    private static func isLineBreak(_ character: Character) -> Bool {
        character == "\n" || character == "\r" || character == "\r\n"
    }

    private static func strongDelimiterCanOpen(
        previous: Character?,
        next: Character?
    ) -> Bool {
        let previousIsWhitespace = previous.map(isMarkdownWhitespace) ?? true
        let nextIsWhitespace = next.map(isMarkdownWhitespace) ?? true
        let previousIsPunctuation = previous.map(isMarkdownPunctuation) ?? false
        let nextIsPunctuation = next.map(isMarkdownPunctuation) ?? false
        return !nextIsWhitespace
            && (!nextIsPunctuation || previousIsWhitespace || previousIsPunctuation)
    }

    private static func strongDelimiterCanClose(
        previous: Character?,
        next: Character?
    ) -> Bool {
        let previousIsWhitespace = previous.map(isMarkdownWhitespace) ?? true
        let nextIsWhitespace = next.map(isMarkdownWhitespace) ?? true
        let previousIsPunctuation = previous.map(isMarkdownPunctuation) ?? false
        let nextIsPunctuation = next.map(isMarkdownPunctuation) ?? false
        return !previousIsWhitespace
            && (!previousIsPunctuation || nextIsWhitespace || nextIsPunctuation)
    }

    private static func isLineLeadingDelimiter(
        in characters: [Character],
        at index: Int
    ) -> Bool {
        guard index > 0 else { return false }
        var cursor = index - 1
        while true {
            let character = characters[cursor]
            if isLineBreak(character) {
                return true
            }
            if character != " " && character != "\t" {
                return false
            }
            guard cursor > 0 else { return false }
            cursor -= 1
        }
    }

    private static func isCJKPunctuationCloserBoundary(
        previous: Character?,
        next: Character?
    ) -> Bool {
        guard let previous,
              let next,
              isCJKClosingPunctuation(previous),
              !isMarkdownWhitespace(next),
              !isMarkdownPunctuation(next) else { return false }
        return true
    }

    private static func isSupportedStrongOpeningPunctuation(
        _ character: Character
    ) -> Bool {
        switch character {
        case "\"", "“", "‘", "「", "『", "（", "《", "〈", "【", "〔", "〖", "〘", "〚":
            return true
        default:
            return false
        }
    }

    private static func isCJKClosingPunctuation(_ character: Character) -> Bool {
        switch character {
        case "”", "’", "」", "』", "）", "》", "〉", "】", "〕", "〗", "〙", "〛",
             "。", "！", "？", "；", "：", "，", "、":
            return true
        default:
            return false
        }
    }

    private static let markdownWhitespace = CharacterSet.whitespacesAndNewlines
    private static let markdownPunctuation = CharacterSet.punctuationCharacters
    private static let kaomojiSymbols = CharacterSet.symbols

    private static func isMarkdownWhitespace(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy(markdownWhitespace.contains)
    }

    private static func isMarkdownPunctuation(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy(markdownPunctuation.contains)
    }

    private static func containsKaomojiSymbol(_ character: Character) -> Bool {
        character.unicodeScalars.contains { kaomojiSymbols.contains($0) }
    }

    private static func isEscaped(_ characters: [Character], at index: Int) -> Bool {
        guard index > 0 else { return false }
        var slashCount = 0
        var cursor = index - 1
        while characters[cursor] == "\\" {
            slashCount += 1
            guard cursor > 0 else { break }
            cursor -= 1
        }
        return !slashCount.isMultiple(of: 2)
    }
}

private final class MarkdownBlockCacheEntry {
    let blocks: [MarkdownRenderBlock]
    init(blocks: [MarkdownRenderBlock]) { self.blocks = blocks }
}

private final class MarkdownAttributedCacheEntry {
    let text: AttributedString

    init(text: AttributedString) {
        self.text = text
    }
}

/// A display-only completion of the active inline paragraph. Stored Markdown,
/// completed messages and code/table blocks always retain their original source.
/// Ambiguous syntax deliberately stays on the ordinary Markdown path.
private enum StreamingEmphasisPreview {
    static func apply(to blocks: inout [MarkdownRenderBlock], source: String) {
        guard let last = blocks.last, !endsInBlankLine(source) else { return }
        let kind: MarkdownRenderBlock.Kind
        switch last.kind {
        case .text(let text):
            guard let preview = completing(text) else { return }
            kind = .text(preview)
        case .heading(let level, let text):
            guard let preview = completing(text) else { return }
            kind = .heading(level: level, text: preview)
        case .list(var entries):
            guard let entry = entries.last,
                  let preview = completing(entry.content) else { return }
            entries[entries.count - 1].content = preview
            kind = .list(entries)
        case .code, .table, .horizontalRule:
            return
        }
        blocks[blocks.count - 1].kind = kind
    }

    static func completing(_ source: String) -> String? {
        let bytes = source.utf8
        guard containsASCII(0x2A, in: source) else { return nil }
        let start = activeParagraphStart(source)
        guard !source[start...].hasPrefix("    "), !source[start...].hasPrefix("\t") else {
            return nil
        }
        guard start == source.startIndex || bytes[start...].contains(0x2A) else { return nil }

        // Scan ASCII syntax without allocating a Character array for a long
        // paragraph. Unicode boundary checks happen only at candidate delimiters.
        var index = start
        var openers: [Int] = []
        var backticks = 0
        var parentheses = 0
        var escaped = false
        var partialStrongCloser = false
        while index < bytes.endIndex {
            let byte = bytes[index]
            let next = bytes.index(after: index)
            if escaped {
                escaped = false
                index = next
                // A partly escaped star run is ambiguous (\**literal).
                // Do not reinterpret its remaining stars as a new opener.
                if byte == 0x2A {
                    guard index == bytes.endIndex || bytes[index] != 0x2A else { return nil }
                }
                continue
            }
            if byte == 0x5C, backticks == 0 { // Backslash escape.
                escaped = true
                index = next
                continue
            }
            if byte == 0x60 {
                var end = next
                var count = 1
                while end < bytes.endIndex, bytes[end] == byte {
                    count += 1
                    end = bytes.index(after: end)
                }
                if backticks == 0 { backticks = count }
                else if backticks == count { backticks = 0 }
                index = end
                continue
            }
            if backticks != 0 {
                index = next
                continue
            }
            // Links, HTML, math and underscores can change inline precedence.
            // Leave these paragraphs to the existing exact parser.
            if byte == 0x5B || byte == 0x5D || byte == 0x3C || byte == 0x3E
                || byte == 0x24 || byte == 0x5F {
                return nil
            }
            if byte == 0x28 { parentheses += 1 }
            if byte == 0x29 { parentheses = max(0, parentheses - 1) }
            if byte == 0xEF {
                let scalar = source.unicodeScalars[index].value
                if scalar == 0xFF08 { parentheses += 1 }
                if scalar == 0xFF09 { parentheses = max(0, parentheses - 1) }
            }
            guard byte == 0x2A else {
                index = next
                continue
            }

            var end = next
            var count = 1
            while end < bytes.endIndex, bytes[end] == byte {
                count += 1
                end = bytes.index(after: end)
            }
            guard count <= 2 else { return nil }
            if parentheses > 0 {
                // In particular, never consume the star in an unfinished
                // kaomoji such as (*´ω. Final kaomoji handling is unchanged.
                index = end
                continue
            }
            let previous = index > start ? source[source.index(before: index)] : nil
            let following = end < source.endIndex ? source[end] : nil
            let canClose = previous.map { previous in
                !previous.isWhitespace && (following.map {
                    $0.isWhitespace || !isPunctuation(previous) || isPunctuation($0)
                } ?? true)
            } ?? false
            if canClose, openers.last == count {
                openers.removeLast()
            } else if canClose, openers.last == 2, count == 1, end == bytes.endIndex {
                // A ** closer may itself be split across two provider chunks.
                partialStrongCloser = true
            } else if let following, following.isLetter || following.isNumber,
                      canOpen(after: previous, count: count) {
                guard openers.count < 8 else { return nil }
                openers.append(count)
            } else if !openers.isEmpty {
                return nil
            }
            index = end
        }
        guard !openers.isEmpty, backticks == 0, !escaped else { return nil }

        var contentEnd = source.endIndex
        while contentEnd > start, source[source.index(before: contentEnd)].isWhitespace {
            contentEnd = source.index(before: contentEnd)
        }
        let count = openers.reduce(0, +) - (partialStrongCloser ? 1 : 0)
        return String(source[..<contentEnd]) + String(repeating: "*", count: count)
            + source[contentEnd...]
    }

    private static func canOpen(after previous: Character?, count: Int) -> Bool {
        guard let previous else { return true }
        if previous == "/" || previous == "\\" { return false }
        // Avoid turning ASCII multiplication / wildcards (a*b, 2*3) into
        // provisional italics. CJK intraword emphasis remains supported.
        if count == 1, previous.isASCII, previous.isLetter || previous.isNumber {
            return false
        }
        return true
    }

    private static func isPunctuation(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy {
            CharacterSet.punctuationCharacters.contains($0)
                || ($0.isASCII && CharacterSet.symbols.contains($0))
        }
    }

    private static func endsInBlankLine(_ source: String) -> Bool {
        var newlines = 0
        for byte in source.utf8.reversed() {
            if byte == 0x0A {
                newlines += 1
                if newlines == 2 { return true }
            } else if byte != 0x20 && byte != 0x09 && byte != 0x0D {
                return false
            }
        }
        return false
    }

    private static func activeParagraphStart(_ source: String) -> String.Index {
        let bytes = source.utf8
        guard containsASCII(0x0A, in: source) else { return source.startIndex }
        var index = bytes.endIndex
        var afterNewline: String.Index?
        while index > bytes.startIndex {
            index = bytes.index(before: index)
            let byte = bytes[index]
            if byte == 0x0A {
                if let afterNewline { return afterNewline }
                afterNewline = bytes.index(after: index)
            } else if byte != 0x20 && byte != 0x09 && byte != 0x0D {
                afterNewline = nil
            }
        }
        return source.startIndex
    }

    private static func containsASCII(_ byte: UInt8, in source: String) -> Bool {
        source.utf8.withContiguousStorageIfAvailable { $0.contains(byte) }
            ?? source.utf8.contains(byte)
    }
}

// Preserve one document and its fixed code width while bounding display height.
// The measured document size remains the only size reported to the transcript.
private final class CodeViewportTextView: UITextView, TextSelectionAutoscrollDocument {
    var mapsDocumentCoordinates = false

    var selectionAutoscrollDocumentRect: CGRect {
        guard let superview else { return bounds }
        return convert(superview.bounds, from: superview)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            DrawerTextSelectionInteractionGate.register(self)
        } else {
            DrawerTextSelectionInteractionGate.unregister(self)
        }
    }

    override var bounds: CGRect {
        didSet { alignDocumentOrigin() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        alignDocumentOrigin()
    }

    func alignDocumentOrigin() {
        guard mapsDocumentCoordinates else { return }
        let documentCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        if center != documentCenter { center = documentCenter }
    }
}

private final class CodeViewportDocumentView: UIView {
    let textView = CodeViewportTextView(frame: .zero, textContainer: nil)
    private var documentSize = CGSize.zero
    private var usesViewport = false
    private var needsExactLayout = true
    private var updating = false
    private var scrollAncestorIDs: [ObjectIdentifier] = []
    private var observations: [NSKeyValueObservation] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        addSubview(textView)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(size: CGSize, settled: Bool, contentChanged: Bool) {
        if size != documentSize || contentChanged || settled != usesViewport {
            needsExactLayout = true
        }
        documentSize = size
        usesViewport = settled
        setNeedsLayout()
    }

    func invalidateTextLayout() {
        // TextKit invalidates document geometry even for foreground-color edits.
        // Restore exact paragraph positions once per actual coloring transaction.
        needsExactLayout = true
        setNeedsLayout()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            observations.removeAll()
            scrollAncestorIDs.removeAll()
        } else {
            attachScrollObservations()
            updateViewport()
        }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if window != nil { attachScrollObservations() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        attachScrollObservations()
        updateViewport()
    }

    private func attachScrollObservations() {
        guard window != nil else { return }
        let ancestors = sequence(first: superview, next: { $0?.superview })
            .compactMap { $0 as? UIScrollView }
        guard ancestors.map(ObjectIdentifier.init) != scrollAncestorIDs else { return }
        observations.removeAll()
        scrollAncestorIDs = ancestors.map(ObjectIdentifier.init)
        observations = ancestors.map { scroll in
            scroll.observe(\.bounds, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.updateViewport() }
            }
        }
    }

    private func updateViewport() {
        guard !updating, documentSize.width > 0, documentSize.height > 0 else { return }
        updating = true
        defer { updating = false }
        // A document that fits one full screen keeps the original full-host
        // behavior. This includes collapsed previews and ordinary short code.
        let bounded = usesViewport && (window == nil || documentSize.height > (window?.bounds.height ?? 0))
        textView.mapsDocumentCoordinates = bounded
        if textView.isScrollEnabled != bounded { textView.isScrollEnabled = bounded }
        textView.panGestureRecognizer.isEnabled = false
        textView.clipsToBounds = !bounded
        guard bounded else {
            textView.frame = CGRect(origin: .zero, size: documentSize)
            textView.contentOffset = .zero
            return
        }
        // The outer chat and horizontal scroller own the visible interval.
        // Ignore horizontal clipping: resizing code width would reflow TextKit.
        var minY: CGFloat = 0
        var maxY = documentSize.height
        if let window {
            let screen = convert(window.bounds, from: window)
            minY = max(minY, screen.minY)
            maxY = min(maxY, screen.maxY)
            var ancestor = superview
            while let parent = ancestor {
                if parent is UIScrollView || parent.clipsToBounds {
                    let clip = convert(parent.bounds, from: parent)
                    minY = max(minY, clip.minY)
                    maxY = min(maxY, clip.maxY)
                }
                ancestor = parent.superview
            }
        } else {
            maxY = 0
        }
        let originY = min(documentSize.height, max(0, minY))
        let viewportHeight = max(0, maxY - originY)
        let frame = CGRect(x: 0, y: originY, width: documentSize.width, height: viewportHeight)
        if textView.frame != frame { textView.frame = frame }
        if needsExactLayout, window != nil,
           let manager = textView.textLayoutManager, let content = manager.textContentManager {
            manager.ensureLayout(for: content.documentRange)
            needsExactLayout = false
        }
        let offset = CGPoint(x: 0, y: originY)
        if textView.contentOffset != offset { textView.setContentOffset(offset, animated: false) }
        textView.alignDocumentOrigin()
    }
}

extension MessageMarkdownView {
    static func completedBlocks(for text: String) -> [MarkdownRenderBlock] {
        MarkdownRenderCache.blocks(for: text)
    }
}

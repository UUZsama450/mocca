import Foundation
import ZIPFoundation

/// One tool call is one batch. Only names and literal UTF-8 text cross the
/// tool boundary. A path is never resolved against a user or app directory.
struct ReplyFileRequest: Sendable {
    struct Item: Sendable {
        let path: String
        let content: String
    }

    static let source = "mocca_reply_file"
    static let maxCount = 32
    static let maxBytes = 4 * 1024 * 1024
    let items: [Item]
    let zipName: String?

    static var definition: [String: Any] {
        let item: [String: Any] = [
            "type": "object",
            "properties": [
                "filename": ["type": "string"],
                "content": ["type": "string"]
            ],
            "required": ["filename", "content"], "additionalProperties": false
        ]
        let parameters: [String: Any] = [
            "type": "object",
            "properties": [
                "files": ["type": "array", "items": item],
                "zip_name": ["type": "string"]
            ],
            "required": ["files"], "additionalProperties": false
        ]
        return ["type": "function", "function": [
            "name": LocalToolName.sendFiles,
            "description": "Only on request, attach complete new or revised UTF-8 text files (e.g. Swift, Python, HTML/CSS/JS, Markdown, CSV, JSON, SVG, SRT). Send separately unless asked for a ZIP (zip_name, relative paths allowed).",
            "parameters": parameters
        ] as [String: Any]]
    }

    enum Invalid: Error {
        case format, size, path
        var hint: String {
            switch self {
            case .format: return "Use files with filename and full text content. Only text files are supported."
            case .size: return "Send 1-32 files totaling at most 4 MiB."
            case .path: return "Use unique safe filenames. Paths require a ZIP and zip_name must end in .zip."
            }
        }
    }

    private static let extensions: Set<String> = [
        "txt","md","markdown","rst","rtf","tex","bib","log","diff","patch","csv","tsv","json","jsonl",
        "ndjson","xml","plist","strings","stringsdict","xcstrings","xcconfig","xcscheme","pbxproj",
        "swift","m","mm","h","c","cc","cpp","cxx","hpp","cs","fs","kt","kts","java","dart","go","rs",
        "py","pyi","rb","lua","php","r","jl","sql","graphql","proto","scala","sh","bash","zsh","ps1",
        "js","mjs","cjs","ts","jsx","tsx","vue","svelte","html","htm","xhtml","css","scss","less",
        "svg","yaml","yml","toml","ini","cfg","conf","properties","srt","vtt","lrc","ics","mermaid","mmd"
    ]

    static func safeName(_ name: String, allowPath: Bool = false) throws -> String {
        guard name.utf8.count <= 640,
              let path = try? ZIPAttachmentReader.safePath(name, directory: false),
              allowPath || !path.contains("/"),
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .format })
        else { throw Invalid.path }
        let parts = path.components(separatedBy: "/")
        guard parts.count <= 16, parts.allSatisfy({
            !$0.hasPrefix(".") && !$0.hasSuffix(".") && $0.utf8.count <= 200 &&
            $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) &&
            $0.caseInsensitiveCompare("__MACOSX") != .orderedSame
        }) else { throw Invalid.path }
        return path
    }

    init(arguments: [String: Any]) throws {
        guard let files = arguments["files"] as? [[String: Any]] else { throw Invalid.format }
        guard (1...Self.maxCount).contains(files.count) else { throw Invalid.size }
        var zip: String?
        if let value = arguments["zip_name"], !(value is NSNull) {
            guard let name = value as? String else { throw Invalid.path }
            if !name.isEmpty {
                let path = try Self.safeName(name)
                guard path.lowercased().hasSuffix(".zip") else { throw Invalid.path }
                zip = path
            }
        }
        var names = Set<String>(), folders = Set<String>()
        var total = 0
        var result: [Item] = []
        for file in files {
            guard let name = file["filename"] as? String, let content = file["content"] as? String
            else { throw Invalid.format }
            total += content.utf8.count
            guard total <= Self.maxBytes else { throw Invalid.size }
            let path = try Self.safeName(name, allowPath: zip != nil)
            let key = path.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            let leaf = (key as NSString).lastPathComponent
            guard Self.extensions.contains((leaf as NSString).pathExtension) ||
                  ["readme", "license", "makefile", "dockerfile", "gemfile", "podfile"].contains(leaf),
                  !content.utf8.contains(0) else { throw Invalid.format }
            guard names.insert(key).inserted, !folders.contains(key) else { throw Invalid.path }
            var parent = (key as NSString).deletingLastPathComponent
            while !parent.isEmpty {
                guard !names.contains(parent) else { throw Invalid.path }
                folders.insert(parent)
                parent = (parent as NSString).deletingLastPathComponent
            }
            result.append(Item(path: path, content: content))
        }
        zipName = zip
        items = result
    }

    /// GeneratedChatFile removes every unclaimed temporary file on failure,
    /// cancellation or a stale response. No file is shown before the batch ends.
    func prepare() async throws -> [GeneratedChatFile] {
        let task = Task.detached(priority: .userInitiated) { try writeFiles() }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: { task.cancel() }
    }

    private func writeFiles() throws -> [GeneratedChatFile] {
        let temp = FileManager.default.temporaryDirectory
        if let zipName {
            let url = temp.appendingPathComponent(UUID().uuidString)
            do {
                try writeArchive(to: url)
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size > 0 else { throw CocoaError(.fileWriteUnknown) }
                return [GeneratedChatFile(url: url, name: zipName, mimeType: "application/zip", byteCount: size)]
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
        }
        return try items.map { item in
            try Task.checkCancellation()
            let url = temp.appendingPathComponent(UUID().uuidString)
            let data = Data(item.content.utf8)
            try data.write(to: url, options: .atomic)
            return GeneratedChatFile(url: url, name: item.path, mimeType: "text/plain", byteCount: data.count)
        }
    }

    private func writeArchive(to url: URL) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for item in items {
            try Task.checkCancellation()
            let data = Data(item.content.utf8)
            try archive.addEntry(with: item.path, type: .file, uncompressedSize: Int64(data.count),
                                 compressionMethod: data.isEmpty ? .none : .deflate) { offset, size in
                try Task.checkCancellation()
                let start = Int(offset)
                return data.subdata(in: start..<min(data.count, start + size))
            }
        }
    }
}

enum ReplyFileReading {
    static func supports(_ name: String) -> Bool {
        switch (name as NSString).pathExtension.lowercased() {
        case "md", "markdown", "txt": true
        default: name.lowercased() == "readme"
        }
    }

    /// Provider files can contain arbitrary bytes. Leave unsupported files
    /// on the existing Quick Look path without loading a large binary.
    static func read(_ url: URL, name: String) throws -> String? {
        guard supports(name),
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= ReplyFileRequest.maxBytes else { return nil }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= ReplyFileRequest.maxBytes, !data.contains(0) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

import SwiftUI
import QuickLook

/// Keep UUID storage names internal. Export a temporary copy with the original
/// filename so even an edit in another app cannot modify the archived reply.
private final class ReplyFileExport: Identifiable, Sendable {
    let url: URL
    let directory: URL

    init(_ attachment: MessageAttachment) throws {
        guard let source = attachment.localURL, source.isFileURL,
              let name = try? ReplyFileRequest.safeName(attachment.fileName ?? "") else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory
        url = directory.appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: source, to: url)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

private enum ReplyFilePresentation: Sendable {
    case reader(MessageAttachment, String)
    case external(ReplyFileExport)

    // Read the archive in place. Only Quick Look and the share sheet need a
    // disposable, correctly named copy that is safe for another app to edit.
    @concurrent static func prepare(_ attachment: MessageAttachment, preview: Bool) async throws -> Self {
        if preview, let url = attachment.localURL, url.isFileURL,
           let name = try? ReplyFileRequest.safeName(attachment.fileName ?? ""),
           let text = try ReplyFileReading.read(url, name: name) {
            return .reader(attachment, text)
        }
        return .external(try ReplyFileExport(attachment))
    }
}

struct ReplyFileActions: ViewModifier {
    let attachment: MessageAttachment
    let messageID: UUID?
    @Environment(AppModel.self) private var model
    @State private var export: ReplyFileExport?
    @State private var previewURL: URL?
    @State private var reader: Reading?
    @State private var sharing = false
    @State private var preparing = false

    private struct Reading: Identifiable {
        let attachment: MessageAttachment
        let text: String
        var id: UUID { attachment.id }
    }

    func body(content: Content) -> some View {
        Button {
            guard DrawerInlineActionTapGate.allowsAction else { return }
            prepare(preview: true)
        } label: { content }
        .buttonStyle(.plain)
        .contextMenu {
            if let messageID {
                Button { prepare(preview: true) } label: {
                    Label(L10n.lookup("预览"), systemImage: "eye")
                }
                Button { prepare(preview: false) } label: {
                    Label(L10n.lookup("保存或分享"), systemImage: "square.and.arrow.up")
                }
                Button {
                    Task { await model.reattachReplyFile(attachment, messageID: messageID) }
                } label: {
                    Label(L10n.lookup("添加到输入框"), systemImage: "paperclip")
                }
                Divider()
                Button {
                    model.setReplyFileContext(!attachment.includesReplyFileContent, messageID: messageID,
                                              attachmentID: attachment.id)
                } label: {
                    if attachment.includesReplyFileContent {
                        Label(L10n.lookup("从上下文排除"), systemImage: "eye.slash")
                    } else {
                        Label(L10n.lookup("加入上下文"), systemImage: "eye")
                    }
                }
            }
        }
        .disabled(preparing)
        .accessibilityIdentifier("replyFile." + (attachment.fileName ?? ""))
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { _, value in if value == nil { export = nil } }
        .fullScreenCover(item: $reader) { file in
            ReplyFileReader(attachment: file.attachment, text: file.text)
        }
        .sheet(isPresented: $sharing, onDismiss: { export = nil }) {
            if let export { ActivityShareSheet(items: [export.url]) }
        }
    }

    private func prepare(preview: Bool) {
        guard !preparing else { return }
        preparing = true
        Task {
            defer { preparing = false }
            do {
                switch try await ReplyFilePresentation.prepare(attachment, preview: preview) {
                case .reader(let attachment, let text):
                    reader = Reading(attachment: attachment, text: text)
                case .external(let file):
                    export = file
                    if preview, QLPreviewController.canPreview(file.url as NSURL) { previewURL = file.url }
                    else { sharing = true }
                }
            } catch {
                model.presentError(L10n.format("无法读取文件“%@”", [attachment.fileName ?? L10n.lookup("文件")]))
            }
        }
    }
}

/// Prepared once per presentation. No work is scheduled by the chat row.
private struct ReplyFileLayout: Sendable {
    typealias Section = MarkdownDocumentParser.FileSection
    let sections: [Section]
    var sourceOnly = false

    @concurrent static func prepare(_ text: String) async -> Self {
        // Bound exceptionally dense files before creating a Markdown tree.
        // Ordinary notes with no syntax skip the parser entirely.
        var markers = 0, lines = 0
        for byte in text.utf8 {
            switch byte {
            case 10, 13: lines += 1
            case 9, 35, 36, 38, 42, 43, 45, 46, 60, 61, 62, 91, 92, 95, 96, 124, 126:
                markers += 1
            default: continue
            }
            if markers > 131_072 || lines > 65_536 { return literal(text, sourceOnly: true) }
        }
        guard markers > 0 || text.contains("    ") else { return literal(text) }
        guard !Task.isCancelled, let sections = MarkdownDocumentParser.fileSections(in: text) else {
            return literal(text)
        }
        // Never ask TextKit or a SwiftUI Grid to lay out an unbounded single
        // container. An unusually complex file remains readable in full.
        for section in sections {
            if section.source.utf8.count > 131_072 { return literal(text, sourceOnly: true) }
            for block in section.blocks {
                switch block.kind {
                case .table(let table) where table.header.count * (table.rows.count + 1) > 768:
                    return literal(text, sourceOnly: true)
                case .list(let items) where items.count > 512:
                    return literal(text, sourceOnly: true)
                default: break
                }
            }
        }
        return Self(sections: sections)
    }

    // Keep long literal documents lazy too. Split only at actual line breaks.
    private static func literal(_ text: String, sourceOnly: Bool = false) -> Self {
        let bytes = text.utf8
        var parts: [Section] = []
        var start = bytes.startIndex
        while bytes.distance(from: start, to: bytes.endIndex) > 8192, !Task.isCancelled {
            let from = bytes.index(start, offsetBy: 8192)
            guard let newline = bytes[from...].firstIndex(of: 10) else { break }
            let end = bytes.index(after: newline)
            parts.append(.init(source: String(text[start..<end]), blocks: []))
            start = end
        }
        if start < bytes.endIndex {
            parts.append(.init(source: parts.isEmpty ? text : String(text[start...]), blocks: []))
        }
        return Self(sections: parts, sourceOnly: sourceOnly)
    }
}

private struct ReplyFileReader: View {
    let attachment: MessageAttachment
    let text: String
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var layout: ReplyFileLayout?
    @State private var showingSource = false
    @State private var share: ReplyFileExport?
    @State private var preparingShare = false
    @StateObject private var find = ReplyFileFind()
    @State private var landing: Int?

    private var name: String { attachment.fileName ?? L10n.lookup("文件") }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                Group {
                    if text.isEmpty {
                        ContentUnavailableView(L10n.lookup("空白文件"), systemImage: "doc.text")
                    } else if let layout {
                        let source = showingSource || layout.sourceOnly
                        if layout.sections.count == 1, source || layout.sections[0].blocks.isEmpty {
                            plainText(source: source)
                        } else {
                            rendered(layout.sections, source: source)
                        }
                    } else {
                        ProgressView()
                    }
                }
                // Keep the current scroll position without letting the original
                // list show through the Find panel's transparent scroll edges.
                .opacity(find.hit == nil ? 1 : 0)
                .allowsHitTesting(find.hit == nil)
                .accessibilityHidden(find.hit != nil)
                .onChange(of: find.hit) { _, hit in
                    if let hit { landing = hit.section }
                }
                .onChange(of: find.active) { _, active in
                    if !active, let landing {
                        if let layout, layout.sections.count > 1 { proxy.scrollTo(landing, anchor: .center) }
                        self.landing = nil
                    }
                }
            }
            .navigationTitle(Text(verbatim: (name as NSString).deletingPathExtension))
            .navigationBarTitleDisplayMode(.inline)
            .modifier(ReaderTitleMenu(canSwitch: layout?.sourceOnly == false, source: $showingSource))
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L10n.lookup("关闭"), systemImage: "xmark") { dismiss() }
                        .accessibilityIdentifier("replyReader.close")
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button(L10n.lookup("在文件中查找"), systemImage: "magnifyingglass") {
                        if let layout { find.present(layout) }
                    }
                    .disabled(layout == nil)
                    .accessibilityIdentifier("replyReader.find")
                    Spacer()
                    Button(L10n.lookup("保存或分享"), systemImage: "square.and.arrow.up", action: shareOriginal)
                        .disabled(preparingShare)
                        .accessibilityIdentifier("replyReader.share")
                }
            }
            .toolbar(find.active ? .hidden : .automatic, for: .bottomBar)
            .overlay {
                if let hit = find.hit, let layout {
                    ReplyFileFindResults(sections: layout.sections, hit: hit,
                                         size: CGFloat(model.preferences.chatFontScale) * 15)
                        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
                }
            }
        }
        .background(ReplyFileFindHost(find: find))
        .onChange(of: showingSource) { _, _ in find.interaction?.dismissFindNavigator() }
        .onDisappear { find.interaction?.dismissFindNavigator() }
        .tint(Color(uiColor: .label))
        .sheet(item: $share) { file in ActivityShareSheet(items: [file.url]) }
        .task {
            guard layout == nil, !text.isEmpty else { return }
            let result = await ReplyFileLayout.prepare(text)
            if !Task.isCancelled { layout = result }
        }
    }

    /// An empty or source-only document has no second mode to switch to.
    private struct ReaderTitleMenu: ViewModifier {
        let canSwitch: Bool
        @Binding var source: Bool

        func body(content: Content) -> some View {
            if canSwitch {
                content.toolbarTitleMenu {
                    Picker(L10n.lookup("文件操作"), selection: $source) {
                        Label(L10n.lookup("预览"), systemImage: "doc.richtext").tag(false)
                        Label(L10n.lookup("原文"), systemImage: "doc.plaintext").tag(true)
                    }
                    .pickerStyle(.inline)
                }
            } else {
                content
            }
        }
    }

    private func shareOriginal() {
        guard !preparingShare else { return }
        preparingShare = true
        Task {
            defer { preparingShare = false }
            do {
                share = try await Task.detached(priority: .userInitiated) { [attachment] in
                    try ReplyFileExport(attachment)
                }.value
            } catch {
                model.presentError(L10n.format("无法读取文件“%@”", [name]))
            }
        }
    }

    private func plainText(source: Bool) -> some View {
        let size = CGFloat(model.preferences.chatFontScale)
        return ReplyFileTextView(text: text,
            font: source ? .monospacedSystemFont(ofSize: 15 * size, weight: .regular)
                         : AppFontStore.uiFont(postScriptName: model.preferences.appFontPostScriptName, size: 18 * size),
            lineSpacing: CGFloat(model.preferences.assistantMessageLineSpacing))
            .id(source)
    }

    private func rendered(_ sections: [ReplyFileLayout.Section], source: Bool) -> some View {
        let settings = model.preferences
        let sizing = MarkdownSliceHeight(settings)
        return List(0..<sections.count, id: \.self) { index in
            let part = sections[index]
            let isLast = index == sections.count - 1
            Group {
                if source || part.blocks.isEmpty {
                    // The row boundary supplies exactly one line ending.
                    let omitBreak = !isLast && part.source.last?.isNewline == true
                    Text(verbatim: omitBreak ? String(part.source.dropLast()) : part.source)
                        .font(source ? .system(size: sizing.fontSize * 5 / 6, design: .monospaced)
                                     : AppFontStore.swiftUIFont(postScriptName: settings.appFontPostScriptName,
                                                                size: sizing.fontSize))
                        .lineSpacing(sizing.lineSpacing)
                        .textSelection(.enabled)
                } else {
                    MessageMarkdownView(
                        text: part.source,
                        fontSize: sizing.fontSize,
                        lineSpacing: sizing.lineSpacing,
                        listItemSpacing: sizing.itemSpacing,
                        blockSpacingScale: CGFloat(settings.assistantMarkdownBlockSpacingScale),
                        codeBlockAppearance: settings.codeBlockAppearance,
                        prefersUnifiedNativeSelection: true,
                        selectionTintColor: Color(uiColor: model.themeTextSelectionUIColor),
                        fontName: settings.appFontPostScriptName
                    )
                    .environment(\.markdownViewportSlice, MarkdownViewportSlice(
                        messageID: attachment.id, index: index, count: sections.count, blocks: part.blocks, sizing: sizing))
                }
            }
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: index == 0 ? 20 : 0, leading: 20,
                                      bottom: isLast ? 20 : (source || part.blocks.isEmpty ? sizing.lineSpacing : sizing.gap),
                                      trailing: 20))
        }
        .listStyle(.plain)
        .contentMargins(.bottom, sections.count > 1 ? 72 : 0, for: .scrollContent)
        .environment(\.defaultMinListRowHeight, 0)
        .environment(\.messageInlineActionAdmission, MessageInlineActionAdmission())
    }
}

/// Allow native range selection across the original lines of a short file.
private struct ReplyFileTextView: UIViewRepresentable {
    let text: String
    let font: UIFont
    let lineSpacing: CGFloat

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView(usingTextLayoutManager: true)
        view.isEditable = false
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: 16, left: 15, bottom: 24, right: 15)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        view.attributedText = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: UIColor.label, .paragraphStyle: paragraph
        ])
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}
}

/// The system supplies the Find bar, keyboard commands and result counter.
/// Search the original sections so Markdown delimiters, code and cells all
/// remain searchable. Keep counts per section, not one object per occurrence.
private struct ReplyFileMatches: Sendable {
    struct Group: Sendable {
        let section: Int
        let indices: Range<Int>
    }
    struct Hit: Equatable, Sendable {
        let section: Int
        let range: NSRange
    }
    let expression: NSRegularExpression
    let groups: [Group]
    var count: Int { groups.last?.indices.upperBound ?? 0 }

    @concurrent static func search(_ query: String, in sections: [ReplyFileLayout.Section]) async -> Self? {
        guard !query.isEmpty, let expression = try? NSRegularExpression(
            pattern: query, options: [.ignoreMetacharacters, .caseInsensitive]
        ) else { return nil }
        var groups: [Group] = []
        var total = 0
        for (index, part) in sections.enumerated() {
            guard !Task.isCancelled else { return nil }
            let count = expression.numberOfMatches(in: part.source, range: NSRange(location: 0, length: part.source.utf16.count))
            if count > 0 {
                groups.append(Group(section: index, indices: total..<(total + count)))
                total += count
            }
        }
        return Self(expression: expression, groups: groups)
    }

    @concurrent func hit(at index: Int, in sections: [ReplyFileLayout.Section]) async -> Hit? {
        guard let group = groups.first(where: { $0.indices.contains(index) }) else { return nil }
        let text = sections[group.section].source
        var current = group.indices.lowerBound
        var hit: Hit?
        expression.enumerateMatches(in: text, range: NSRange(location: 0, length: text.utf16.count)) { match, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            if current == index, let match {
                hit = Hit(section: group.section, range: match.range)
                stop.pointee = true
            }
            current += 1
        }
        return hit
    }
}

@MainActor
private final class ReplyFileFind: UIFindSession, UIFindInteractionDelegate, ObservableObject {
    @Published private(set) var hit: ReplyFileMatches.Hit?
    @Published private(set) var active = false
    weak var interaction: UIFindInteraction?
    private var sections: [ReplyFileLayout.Section] = []
    private var work: Task<Void, Never>?
    private var matches: ReplyFileMatches?
    private var index = NSNotFound

    override var resultCount: Int { matches?.count ?? 0 }
    override var highlightedResultIndex: Int { index }

    func present(_ layout: ReplyFileLayout) {
        sections = layout.sections
        interaction?.searchText = ""
        interaction?.presentFindNavigator(showingReplace: false)
    }

    func findInteraction(_ interaction: UIFindInteraction, sessionFor view: UIView) -> UIFindSession? { self }

    func findInteraction(_ interaction: UIFindInteraction, didBegin session: UIFindSession) {
        active = true
        interaction.updateResultCount()
    }

    func findInteraction(_ interaction: UIFindInteraction, didEnd session: UIFindSession) {
        active = false
        invalidateFoundResults()
        sections = []
    }

    override func invalidateFoundResults() {
        work?.cancel()
        matches = nil
        index = NSNotFound
        hit = nil
    }

    override func performSearch(query: String, options: UITextSearchOptions?) {
        work?.cancel()
        index = NSNotFound
        matches = nil
        let parts = sections
        work = Task { [weak self] in
            let found = await ReplyFileMatches.search(query, in: parts)
            let first = await found?.hit(at: 0, in: parts)
            guard let self, !Task.isCancelled else { return }
            matches = found
            index = first == nil ? NSNotFound : 0
            hit = first
            interaction?.updateResultCount()
        }
    }

    override func highlightNextResult(in direction: UITextStorageDirection) {
        guard let matches, matches.count > 0 else { return }
        work?.cancel()
        index = (index + matches.count + (direction == .forward ? 1 : -1)) % matches.count
        work = Task { [weak self, sections, index] in
            let next = await matches.hit(at: index, in: sections)
            guard let self, !Task.isCancelled else { return }
            hit = next
            interaction?.updateResultCount()
        }
    }
}

private struct ReplyFileFindHost: UIViewRepresentable {
    let find: ReplyFileFind
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let interaction = UIFindInteraction(sessionDelegate: find)
        interaction.optionsMenuProvider = { _ in nil }
        view.addInteraction(interaction)
        find.interaction = interaction
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// Only the focused row is split into prefix, matching line and suffix. This
/// gives the selected line its own scroll target even in a very long chapter.
private struct ReplyFileFindResults: View {
    let sections: [ReplyFileLayout.Section]
    let hit: ReplyFileMatches.Hit
    let size: CGFloat

    var body: some View {
        let text = sections[hit.section].source as NSString
        let line = text.lineRange(for: hit.range)
        ScrollViewReader { proxy in
            List(0..<(sections.count + 2), id: \.self) { row in
                Group {
                    switch row - hit.section {
                    case 0:
                        if line.location > 0 { literal(text.substring(to: line.location)) }
                    case 1:
                        let run = NSRange(location: hit.range.location - line.location, length: hit.range.length)
                        Text(marked(text.substring(with: line), range: run))
                    case 2:
                        if NSMaxRange(line) < text.length { literal(text.substring(from: NSMaxRange(line))) }
                    default:
                        literal(sections[row < hit.section ? row : row - 2].source)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                .listRowSeparator(.hidden)
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 0)
            .font(.system(size: size, design: .monospaced))
            .contentMargins(.top, 16, for: .scrollContent)
            .contentMargins(.bottom, 88, for: .scrollContent)
            .onChange(of: hit, initial: true) { _, target in
                proxy.scrollTo(target.section + 1, anchor: .center)
            }
        }
    }

    private func literal(_ text: String) -> Text {
        Text(verbatim: text.last?.isNewline == true ? String(text.dropLast()) : text)
    }

    private func marked(_ text: String, range: NSRange) -> AttributedString {
        let string = NSMutableAttributedString(string: text.last?.isNewline == true ? String(text.dropLast()) : text)
        if NSMaxRange(range) <= string.length {
            string.addAttributes([.backgroundColor: UIColor.systemYellow, .foregroundColor: UIColor.black], range: range)
        }
        return AttributedString(string)
    }
}

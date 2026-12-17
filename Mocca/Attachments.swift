import CryptoKit
import ImageIO
import QuickLook
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension MessageAttachment {
    var isGeneratedReplyFile: Bool {
        kind == .file && (metadata["source"] == AttachmentStore.generatedFileSource || metadata["source"] == ReplyFileRequest.source)
    }

    /// Local send_files outputs are user-requested text, just like a code
    /// block. Remote provider artifacts (PDFs, binaries, etc.) remain name-only.
    var includesReplyFileContent: Bool {
        kind == .file && metadata["source"] == ReplyFileRequest.source && metadata["file_context"] != "excluded"
    }

    var allowsGeneratedHistory: Bool {
        metadata["generated_history"] == "enabled"
    }
    var isGeneratedReplyImage: Bool {
        guard kind == .image, let source = metadata["source"] else { return false }
        return ["openai_responses_image_generation", "openrouter_images", "native_image_generation", "external_image_generation"].contains(source)
    }
}

enum SearchImageLayout {
    enum Block {
        case text(String)
        case gallery([MessageAttachment])
        case tools([ToolEvent])
        case generation(ToolEvent, [MessageAttachment])
    }

    static func digest(_ text: String) -> String {
        Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
    }

    static func blocks(text: String, segments: [String], images: [MessageAttachment], streaming: Bool = false, events: [ToolEvent] = [], generated: [MessageAttachment] = []) -> [Block] {
        let original = segments.map(Block.text)
        guard !images.isEmpty || !events.isEmpty else { return original }
        guard !events.isEmpty || images.contains(where: { $0.metadata["search_text_offset"] != nil }) else {
            return original + [.gallery(images)]
        }

        let signature = streaming ? nil : digest(text)
        var groups: [String.Index: [MessageAttachment]] = [:]
        var footer: [MessageAttachment] = []
        for image in images {
            guard (streaming || image.metadata["search_text_digest"] == signature),
                  let value = image.metadata["search_text_offset"], let offset = Int(value), offset >= 0,
                  let byte = text.utf8.index(text.utf8.startIndex, offsetBy: offset, limitedBy: text.utf8.endIndex),
                  let index = String.Index(byte, within: text) else {
                if !streaming { footer.append(image) }
                continue
            }
            groups[index, default: []].append(image)
        }
        var actions: [String.Index: [ToolEvent]] = [:]
        var legacy: [ToolEvent] = []
        for event in events {
            guard let value = event.metadata["inline_offset"], let offset = Int(value), offset >= 0,
                  streaming || event.metadata["inline_digest"] == signature else {
                legacy.append(event)
                continue
            }
            guard let byte = text.utf8.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex),
                  let anchor = String.Index(byte, within: text) else {
                if !streaming || event.metadata["file_batch"] != nil { legacy.append(event) }
                continue
            }
            actions[anchor, default: []].append(event)
        }
        func items(at index: String.Index) -> [Block] {
            var result: [Block] = []
            var batch: [ToolEvent] = []
            for action in actions[index] ?? [] {
                if ["external_image_generation", "native_image_generation"].contains(action.metadata["source"] ?? "") {
                    if !batch.isEmpty { result.append(.tools(batch)); batch = [] }
                    let pictures = generated.filter { $0.metadata["inline_owner"] == action.id.uuidString }
                    result.append(.generation(action, pictures))
                } else { batch.append(action) }
            }
            if !batch.isEmpty { result.append(.tools(batch)) }
            if let pictures = groups[index] { result.append(.gallery(pictures)) }
            return result
        }

        // Segmentation can trim paragraph separators. Locate each visible
        // segment in order, keeping galleries in those separators in order too.
        var blocks: [Block] = legacy.isEmpty ? [] : [.tools(legacy)]
        var anchors = Set(groups.keys).union(actions.keys).sorted()[...]
        var cursor = text.startIndex
        for segment in segments where !segment.isEmpty {
            guard let range = text.range(of: segment, options: .literal, range: cursor..<text.endIndex) else {
                return (events.isEmpty ? [] : [Block.tools(events)]) + original + (images.isEmpty ? [] : [.gallery(images)])
            }
            var start = range.lowerBound
            while let anchor = anchors.first, anchor <= range.upperBound {
                if anchor > start { appendText(text[start..<anchor], to: &blocks) }
                blocks.append(contentsOf: items(at: anchor))
                start = max(start, anchor)
                anchors = anchors.dropFirst()
            }
            appendText(text[start..<range.upperBound], to: &blocks)
            cursor = range.upperBound
        }
        for anchor in anchors { blocks.append(contentsOf: items(at: anchor)) }
        if !footer.isEmpty { blocks.append(.gallery(footer)) }
        return blocks
    }

    private static func appendText(_ slice: Substring, to blocks: inout [Block]) {
        var value = slice
        while value.first?.isNewline == true { value = value.dropFirst() }
        while value.last?.isNewline == true { value = value.dropLast() }
        if !value.allSatisfy(\.isWhitespace) { blocks.append(.text(String(value))) }
    }
}

enum AttachmentStore {
    struct FileImportInspection: Sendable {
        let sourceURL: URL
        let fileName: String
        let kind: MessageAttachment.Kind
        let mimeType: String?
        let byteCount: Int64
        let contentSHA256: String
        let duplicate: MessageAttachment?
    }

    struct ReclaimResult {
        var removedFileCount = 0
        var removedByteCount: Int64 = 0
    }

    static let generatedFileSource = "mistral_generated_file"
    static let contentSHA256MetadataKey = "content_sha256"
    static let pastedTextMetadataKey = "mocca_pasted_text"
    private static let pastedTextMetadataVersion = "utf8_v1"
    private static let maxImageDimension: CGFloat = 2048
    static let largeContentApprovedMetadataKey = "mocca_large_content_approved"
    private static let hashReadChunkSize = 1_048_576
    private static let imagePreparationQueue = DispatchQueue(
        label: "com.mocca.image-preparation", qos: .userInitiated
    )

    static func directory() throws -> URL {
        guard let root = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw ConversationStoreError.missingApplicationSupport
        }
        let directory = root.appendingPathComponent("Attachments", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func resolvePersistedLocalURL(_ reference: String?) -> URL? {
        guard let reference, !reference.isEmpty else { return nil }
        let parsedURL = URL(string: reference)
        let storageName: String
        if parsedURL?.scheme != nil {
            storageName = parsedURL?.lastPathComponent ?? ""
        } else {
            storageName = (reference as NSString).lastPathComponent
        }
        guard !storageName.isEmpty,
              storageName != ".",
              storageName != "/",
              let currentDirectory = try? directory() else {
            return parsedURL
        }
        return currentDirectory.appendingPathComponent(storageName)
    }

    static func persistedLocalReference(for url: URL?) -> String? {
        guard let storageName = url?.lastPathComponent,
              !storageName.isEmpty else { return nil }
        return storageName
    }

    static func prepareImage(data: Data, id: UUID, quality: Int) async -> MessageAttachment? {
        await prepareImage(id: id, quality: quality) { UIImage(data: data) }
    }

    static func prepareImage(_ image: UIImage, id: UUID, quality: Int) async -> MessageAttachment? {
        await prepareImage(id: id, quality: quality) { image }
    }

    private static func prepareImage(
        id: UUID, quality: Int, makeImage: @escaping @Sendable () -> UIImage?
    ) async -> MessageAttachment? {
        guard !Task.isCancelled else { return nil }
        return await withCheckedContinuation { continuation in
            imagePreparationQueue.async {
                let attachment = autoreleasepool {
                    makeImage().flatMap { saveImage($0, quality: quality, id: id) }
                }
                continuation.resume(returning: attachment)
            }
        }
    }

    static func saveImage(_ image: UIImage, quality: Int = 100, id: UUID = UUID()) -> MessageAttachment? {
        let scaled = downscaled(image)
        let compressionQuality = CGFloat(min(max(quality, 1), 100)) / 100
        guard let data = scaled.jpegData(compressionQuality: compressionQuality),
              let directory = try? directory() else {
            return nil
        }
        let url = directory.appendingPathComponent("\(id.uuidString).jpg")
        guard (try? data.write(to: url, options: .atomic)) != nil else { return nil }
        return MessageAttachment(
            id: id,
            kind: .image,
            localURL: url,
            fileName: url.lastPathComponent,
            mimeType: "image/jpeg",
            byteCount: Int64(data.count)
        )
    }

    /// Persist an image returned by a provider without recompressing it.
    static func saveGeneratedImage(data: Data, mimeType: String) -> MessageAttachment? {
        guard !data.isEmpty,
              let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(imageSource) > 0,
              let directory = try? directory() else {
            return nil
        }

        let type = UTType(mimeType: mimeType)
        let fileExtension = type?.preferredFilenameExtension ?? "png"
        let id = UUID()
        let destination = directory.appendingPathComponent("\(id.uuidString).\(fileExtension)")
        guard (try? data.write(to: destination, options: .atomic)) != nil else { return nil }

        return MessageAttachment(
            id: id,
            kind: .image,
            localURL: destination,
            fileName: destination.lastPathComponent,
            mimeType: type?.preferredMIMEType ?? mimeType,
            byteCount: Int64(data.count),
            metadata: ["source": "openai_responses_image_generation"]
        )
    }

    static func storeGeneratedFile(_ file: GeneratedChatFile, source: String = generatedFileSource) throws -> MessageAttachment {
        let id = UUID()
        let ext = (file.name as NSString).pathExtension
        var url = try directory().appendingPathComponent(id.uuidString)
        if !ext.isEmpty, ext.utf8.count <= 16, ext.allSatisfy({ $0.isLetter || $0.isNumber }) {
            url.appendPathExtension(ext)
        }
        try FileManager.default.moveItem(at: file.url, to: url)
        return MessageAttachment(id: id, kind: .file, localURL: url, fileName: file.name,
                                 mimeType: file.mimeType, byteCount: Int64(file.byteCount),
                                 metadata: ["source": source])
    }

    static func savePastedText(_ text: String) async throws -> MessageAttachment {
        let saved = try await PastedTextAttachmentIO.save(text) {
            try directory()
        }
        return MessageAttachment(
            id: saved.id,
            kind: .file,
            localURL: saved.url,
            fileName: "粘贴文本.txt",
            mimeType: "text/plain",
            byteCount: saved.byteCount,
            metadata: [
                pastedTextMetadataKey: pastedTextMetadataVersion,
                contentSHA256MetadataKey: saved.sha256
            ]
        )
    }

    static func isPastedText(_ attachment: MessageAttachment) -> Bool {
        attachment.metadata[pastedTextMetadataKey] == pastedTextMetadataVersion
    }

    static func readPastedTextContent(of attachment: MessageAttachment) async throws -> String {
        guard isPastedText(attachment), attachment.kind == .file,
              attachment.mimeType == "text/plain",
              let url = attachment.localURL,
              let byteCount = attachment.byteCount,
              let hash = attachment.metadata[contentSHA256MetadataKey] else {
            throw PastedTextAttachmentError.invalidAttachment
        }
        return try await PastedTextAttachmentIO.read(
            from: url, expectedByteCount: byteCount, expectedSHA256: hash
        )
    }

    static func inspectFileForImport(
        from sourceURL: URL,
        existingAttachments: [MessageAttachment]
    ) async -> FileImportInspection? {
        await Task.detached(priority: .userInitiated) {
            let accessing = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if accessing {
                    sourceURL.stopAccessingSecurityScopedResource()
                }
            }

            guard let byteCount = regularFileByteCount(at: sourceURL),
                  let contentSHA256 = try? sha256Hex(of: sourceURL) else {
                return nil
            }

            let type = UTType(filenameExtension: sourceURL.pathExtension)
            let kind: MessageAttachment.Kind = type?.conforms(to: .image) == true
                ? .image
                : .file
            var seenStorageReferences = Set<String>()
            let duplicate = existingAttachments.first { attachment in
                guard let localURL = attachment.localURL,
                      FileManager.default.fileExists(atPath: localURL.path),
                      let storageReference = persistedLocalReference(for: localURL),
                      seenStorageReferences.insert(storageReference).inserted,
                      (attachment.byteCount ?? regularFileByteCount(at: localURL)) == byteCount else {
                    return false
                }
                let existingHash = attachment.metadata[contentSHA256MetadataKey]
                    ?? (try? sha256Hex(of: localURL))
                return existingHash == contentSHA256
            }

            return FileImportInspection(
                sourceURL: sourceURL,
                fileName: sourceURL.lastPathComponent,
                kind: kind,
                mimeType: type?.preferredMIMEType,
                byteCount: byteCount,
                contentSHA256: contentSHA256,
                duplicate: duplicate
            )
        }.value
    }

    static func importFile(
        from sourceURL: URL,
        contentSHA256: String? = nil
    ) -> MessageAttachment? {
        let accessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }
        guard let directory = try? directory() else { return nil }
        let id = UUID()
        let fileName = sourceURL.lastPathComponent
        let destination = directory.appendingPathComponent("\(id.uuidString)_\(fileName)")
        do {
            try FileManager.default.copyItem(at: sourceURL, to: destination)
        } catch {
            return nil
        }

        let type = UTType(filenameExtension: sourceURL.pathExtension)
        let byteCount = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? Int64) ?? nil
        let isImage = type?.conforms(to: .image) ?? false
        return MessageAttachment(
            id: id,
            kind: isImage ? .image : .file,
            localURL: destination,
            fileName: fileName,
            mimeType: type?.preferredMIMEType,
            byteCount: byteCount,
            metadata: contentSHA256.map { [contentSHA256MetadataKey: $0] } ?? [:]
        )
    }

    static func reuseFile(
        from existing: MessageAttachment,
        inspection: FileImportInspection
    ) -> MessageAttachment? {
        guard let localURL = existing.localURL,
              FileManager.default.fileExists(atPath: localURL.path) else {
            return nil
        }
        return MessageAttachment(
            kind: inspection.kind,
            localURL: localURL,
            fileName: inspection.fileName,
            mimeType: inspection.mimeType ?? existing.mimeType,
            byteCount: inspection.byteCount,
            metadata: [contentSHA256MetadataKey: inspection.contentSHA256].merging(
                existing.metadata.filter { $0.key == largeContentApprovedMetadataKey }
            ) { _, approved in approved }
        )
    }

    /// Promote an image carried by an old Kelivo backup into the native
    /// attachment store. Both identifiers are deterministic so importing the
    /// same backup again refreshes the same records instead of creating
    /// another random copy.
    static func importLegacyImage(
        data: Data,
        originalFileName: String,
        storageID: UUID,
        attachmentID: UUID,
        archivePath: String
    ) -> MessageAttachment? {
        let validationOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 8
        ] as CFDictionary
        guard !data.isEmpty,
              let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(imageSource) > 0,
              CGImageSourceCreateThumbnailAtIndex(imageSource, 0, validationOptions) != nil,
              let directory = try? directory() else {
            return nil
        }

        let originalExtension = (originalFileName as NSString).pathExtension.lowercased()
        let isSafeExtension = !originalExtension.isEmpty
            && originalExtension.unicodeScalars.allSatisfy {
                CharacterSet.alphanumerics.contains($0)
            }
        let fileExtension = isSafeExtension ? originalExtension : "img"
        let storageName = "legacy-kelivo-\(storageID.uuidString.lowercased()).\(fileExtension)"
        let destination = directory.appendingPathComponent(storageName)

        let existingByteCount: Int64? = {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: destination.path),
                  let number = attributes[.size] as? NSNumber else {
                return nil
            }
            return number.int64Value
        }()
        if existingByteCount != Int64(data.count) {
            do {
                try data.write(to: destination, options: .atomic)
            } catch {
                return nil
            }
        }

        let type = UTType(filenameExtension: originalExtension)
        return MessageAttachment(
            id: attachmentID,
            kind: .image,
            localURL: destination,
            fileName: originalFileName,
            mimeType: type?.conforms(to: .image) == true ? type?.preferredMIMEType : nil,
            byteCount: Int64(data.count),
            metadata: [
                "source": "old_kelivo",
                "archivePath": archivePath
            ]
        )
    }

    static func delete(_ attachment: MessageAttachment) {
        guard let url = attachment.localURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Filter live UI references before the store checks both durable generations.
    @discardableResult
    static func reclaimUnreferencedFiles(
        referencedBy messagesByConversation: [UUID: [ChatMessage]],
        retaining unsentAttachments: [MessageAttachment] = [],
        removing remove: (Set<String>) -> ReclaimResult
    ) -> ReclaimResult {
        guard let folder = try? directory(),
              let urls = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
              ), !urls.isEmpty else { return ReclaimResult() }
        var unused = Set(urls.map(\.lastPathComponent))
        unused.subtract(unsentAttachments.compactMap { persistedLocalReference(for: $0.localURL) })
        for rows in messagesByConversation.values {
            for row in rows where !row.attachments.isEmpty {
                unused.subtract(row.attachments.compactMap { persistedLocalReference(for: $0.localURL) })
                if unused.isEmpty { return ReclaimResult() }
            }
        }
        return unused.isEmpty ? ReclaimResult() : remove(unused)
    }

    static func removeStoredFiles(named names: Set<String>) -> ReclaimResult {
        var result = ReclaimResult()
        guard !names.isEmpty, let folder = try? directory() else { return result }
        for name in names {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { continue }
            let url = folder.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            do {
                try FileManager.default.removeItem(at: url)
                result.removedFileCount += 1
                result.removedByteCount += Int64(values.fileSize ?? 0)
            } catch {
                continue
            }
        }
        return result
    }

    /// 文本类文件读出内容随消息发送；读不了返回 nil。
    static func readTextContent(of attachment: MessageAttachment) -> String? {
        guard attachment.kind == .file,
              let url = attachment.localURL else {
            return nil
        }
        let type = attachment.mimeType.flatMap { UTType(mimeType: $0) }
            ?? attachment.fileName.flatMap {
                UTType(filenameExtension: ($0 as NSString).pathExtension)
            }
            ?? UTType(filenameExtension: url.pathExtension)
        let fileExtension = ((attachment.fileName ?? url.lastPathComponent) as NSString).pathExtension.lowercased()
        let knownTextExtension = ["txt", "md", "markdown"].contains(fileExtension)
        guard knownTextExtension || type.map({
            $0.conforms(to: .text) || $0.conforms(to: .json) || $0.conforms(to: .xml)
                || $0.conforms(to: .propertyList) || $0.conforms(to: .sourceCode)
        }) == true else { return nil }
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return content
    }

    private static func regularFileByteCount(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [
            .fileSizeKey,
            .isRegularFileKey,
        ]),
        values.isRegularFile == true,
        let fileSize = values.fileSize else {
            return nil
        }
        return Int64(fileSize)
    }

    private static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try handle.read(upToCount: hashReadChunkSize), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func downscaled(_ image: UIImage) -> UIImage {
        let pixelSize = CGSize(
            width: image.size.width * image.scale,
            height: image.size.height * image.scale
        )
        let longest = max(pixelSize.width, pixelSize.height)
        guard longest > maxImageDimension else { return image }
        let scale = maxImageDimension / longest
        let target = CGSize(
            width: max(1, (pixelSize.width * scale).rounded()),
            height: max(1, (pixelSize.height * scale).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        // The target is expressed in pixels. Using the device's 2x/3x screen
        // scale here would silently turn a 2048 px limit into 4096/6144 px.
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

struct CameraPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let controller = UIImagePickerController()
        controller.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onImage: onImage,
            dismiss: { dismiss() }
        )
    }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onImage: (UIImage) -> Void
        let dismiss: () -> Void

        init(
            onImage: @escaping (UIImage) -> Void,
            dismiss: @escaping () -> Void
        ) {
            self.onImage = onImage
            self.dismiss = dismiss
        }

        func imagePickerController(
            _ picker: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            if let image = (info[.editedImage] ?? info[.originalImage]) as? UIImage {
                onImage(image)
            }
            dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            dismiss()
        }
    }
}

/// composer 上方的待发附件条。
struct PendingAttachmentsStrip: View {
    @Environment(AppModel.self) private var model

    private let thumbnailSize: CGFloat = 80

    var body: some View {
        if !model.pendingAttachmentItems.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(model.pendingAttachmentItems) { item in
                        Group {
                            if let attachment = item.attachment, attachment.kind == .image {
                                Button {
                                    let images = model.pendingAttachments.filter { $0.kind == .image }
                                    guard let index = images.firstIndex(where: { $0.id == attachment.id }) else { return }
                                    model.messageImagePreview = MessageImagePreviewPresentation(
                                        images: images,
                                        initialIndex: index,
                                        thumbnailSize: thumbnailSize
                                    )
                                } label: {
                                    AttachmentThumbnail(attachment: attachment, size: thumbnailSize)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(L10n.lookup("预览图片"))
                                .accessibilityValue(attachment.fileName ?? L10n.lookup("图片"))
                            } else if let attachment = item.attachment, DocumentAttachmentReader.supports(attachment) {
                                DocumentAttachmentButton(attachment: attachment) {
                                    AttachmentThumbnail(attachment: attachment, size: thumbnailSize, fileWidth: thumbnailSize)
                                }
                            } else if let attachment = item.attachment {
                                AttachmentThumbnail(attachment: attachment, size: thumbnailSize, fileWidth: thumbnailSize)
                                    .modifier(AttachmentFilePreview(attachment: attachment))
                            } else {
                                PendingImagePreparationCard(didFail: item.didFail)
                                    .frame(width: thumbnailSize, height: thumbnailSize)
                            }
                        }
                        .padding([.top, .trailing], 12)
                        .overlay(alignment: .topTrailing) {
                            Button {
                                model.removePendingAttachment(item.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 24, weight: .semibold))
                                    .foregroundStyle(.white, Color.black.opacity(0.65))
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.lookup("移除附件"))
                            .accessibilityValue(item.attachment?.fileName ?? L10n.lookup("附件"))
                        }
                    }
                }
                .padding(.horizontal, 2)
                .background(DrawerHorizontalScrollProbe())
            }
        }
    }
}

private struct PendingImagePreparationCard: View {
    let didFail: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.06))
            if didFail {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.system(size: 23))
                    .foregroundStyle(.secondary)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.lookup(didFail ? "图片准备失败，请移除后重新选择" : "正在准备图片"))
        .accessibilityIdentifier(didFail ? "composer.image.failed" : "composer.image.preparing")
    }
}

struct AttachmentThumbnail: View {
    let attachment: MessageAttachment
    var size: CGFloat = 58
    var fileWidth: CGFloat? = nil

    var body: some View {
        if attachment.kind == .image {
            MessageImageThumbnail(url: attachment.localURL, size: size, cornerRadius: 12, showsLoadingIndicator: true)
        } else {
            VStack(spacing: 4) {
                Image(systemName: "doc.fill")
                    .font(.system(size: size * 0.32))
                    .foregroundStyle(Color.accentColor)
                Text(attachment.fileName ?? L10n.lookup("文件"))
                    .font(.system(size: fileWidth == nil ? 9 : 11))
                    .lineLimit(1)
                    .truncationMode(fileWidth == nil ? .tail : .middle)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 5)
            .frame(width: fileWidth ?? size, height: size)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
        }
    }
}

/// Shared system preview for generated files and document reading options.
struct AttachmentFilePreview: ViewModifier {
    let attachment: MessageAttachment
    var onError: ((String) -> Void)? = nil
    @Environment(AppModel.self) private var model
    @State private var preview: URL?
    @State private var share = false

    func body(content: Content) -> some View {
        Button {
            guard DrawerInlineActionTapGate.allowsAction else { return }
            guard let url = attachment.localURL, url.isFileURL, FileManager.default.isReadableFile(atPath: url.path) else {
                let message = L10n.format("无法读取文件“%@”", [attachment.fileName ?? L10n.lookup("文件")])
                if let onError { onError(message) } else { model.presentError(message) }
                return
            }
            if QLPreviewController.canPreview(url as NSURL) { preview = url } else { share = true }
        } label: { content }
        .buttonStyle(.plain)
        .quickLookPreview($preview)
        .sheet(isPresented: $share) {
            if let url = attachment.localURL { ActivityShareSheet(items: [url]) }
        }
    }
}

struct MessageAttachmentsView: View {
    let attachments: [MessageAttachment]
    let generatedMessageID: UUID?
    let sourceMessageID: UUID?
    let alignment: HorizontalAlignment
    private let collapsesImages: Bool
    private let collapsedImagesAreExcludedFromHistory: Bool
    private let scrollsMultipleImagesHorizontally: Bool
    @Binding private var imagesExpanded: Bool
    @Environment(AppModel.self) private var model

    private let imageTileSize: CGFloat = 112
    private let searchImageTileSize: CGFloat = 144

    init(
        attachments: [MessageAttachment],
        sourceMessageID: UUID? = nil,
        generatedMessageID: UUID? = nil,
        alignment: HorizontalAlignment = .trailing,
        collapsesImages: Bool = false,
        collapsedImagesAreExcludedFromHistory: Bool = false,
        scrollsMultipleImagesHorizontally: Bool = false,
        imagesExpanded: Binding<Bool> = .constant(true)
    ) {
        self.attachments = attachments
        self.sourceMessageID = sourceMessageID
        self.generatedMessageID = generatedMessageID
        self.alignment = alignment
        self.collapsesImages = collapsesImages
        self.collapsedImagesAreExcludedFromHistory = collapsedImagesAreExcludedFromHistory
        self.scrollsMultipleImagesHorizontally = scrollsMultipleImagesHorizontally
        self._imagesExpanded = imagesExpanded
    }

    private var images: [MessageAttachment] {
        attachments.filter { $0.kind == .image }
    }

    private var files: [MessageAttachment] {
        attachments.filter { $0.kind != .image }
    }

    private var searchImages: [MessageAttachment] {
        images.filter { $0.metadata["source"] == "web_search_image" || (!collapsesImages && $0.isGeneratedReplyImage) }
    }

    private var gridImages: [MessageAttachment] {
        images.filter { $0.metadata["source"] != "web_search_image" && (collapsesImages || !$0.isGeneratedReplyImage) }
    }

    private var imageRows: [[MessageAttachment]] {
        stride(from: 0, to: gridImages.count, by: 2).map { start in
            Array(gridImages[start..<min(start + 2, gridImages.count)])
        }
    }

    private var imageIDs: [UUID] {
        gridImages.map(\.id)
    }

    private var generatedOutputHeader: Bool {
        generatedMessageID != nil && !gridImages.isEmpty && gridImages.allSatisfy(\.isGeneratedReplyImage)
    }

    private var awaitingGeneratedOutput: Bool {
        gridImages.first?.metadata["inline_header"] == "waiting"
    }

    private var optedIn: Bool {
        gridImages.allSatisfy(\.allowsGeneratedHistory)
    }

    private var generatedHistoryLabel: String {
        (optedIn && model.preferences.resendHistoricalImages) ? "按历史设置发送" : "不随历史发送"
    }

    private var imageCollectionTitle: String {
        let generatedSources = ["openai_responses_image_generation", "openrouter_images", "native_image_generation", "external_image_generation"]
        let containsOnlyGeneratedImages = gridImages.allSatisfy {
            guard let source = $0.metadata["source"] else { return false }
            return generatedSources.contains(source)
        }
        let title = containsOnlyGeneratedImages
            ? L10n.lookup("生成图片")
            : L10n.lookup("图片附件")
        return "\(title)（\(gridImages.count)）"
    }

    var body: some View {
        VStack(alignment: alignment, spacing: 6) {
            if !searchImages.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(Array(searchImages.enumerated()), id: \.element.id) { index, attachment in
                            Button {
                                let ready = searchImages.filter { $0.localURL != nil }
                                guard DrawerInlineActionTapGate.allowsAction,
                                      let selected = ready.firstIndex(where: { $0.id == attachment.id }) else { return }
                                model.messageImagePreview = MessageImagePreviewPresentation(
                                    images: ready,
                                    initialIndex: selected,
                                    thumbnailSize: searchImageTileSize
                                )
                            } label: {
                                if attachment.localURL == nil {
                                    RoundedRectangle(cornerRadius: 14)
                                        .fill(Color.secondary.opacity(0.08))
                                        .frame(width: searchImageTileSize, height: searchImageTileSize)
                                        .overlay {
                                            VStack(spacing: 10) {
                                                ProgressView()
                                                if let label = attachment.metadata["inline_stage"] {
                                                    Text(label).modifier(ToolChatTypeface(size: 13)).foregroundStyle(.secondary)
                                                }
                                            }
                                        }
                                } else {
                                    messageImageThumbnail(attachment, size: searchImageTileSize, cornerRadius: 14)
                                }
                            }
                            .buttonStyle(MessageImageThumbnailButtonStyle())
                            .disabled(attachment.localURL == nil)
                            .accessibilityLabel(attachment.metadata["inline_stage"] ?? (attachment.isGeneratedReplyImage
                                ? "打开生成图片"
                                : L10n.format("打开第 %@ 张搜索图片，共 %@ 张", [String(describing: index + 1), String(describing: searchImages.count)])))
                        }
                    }
                    .background(DrawerHorizontalScrollProbe())
                }
                .frame(height: searchImageTileSize)
            }

            if !gridImages.isEmpty {
                if collapsesImages {
                    Button {
                        guard DrawerInlineActionTapGate.allowsAction else { return }
                        withAnimation(.easeInOut(duration: 0.18)) {
                            imagesExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if awaitingGeneratedOutput {
                                Image(systemName: "photo")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 38, height: 38)
                                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                            } else {
                                messageImageThumbnail(gridImages[0], size: 38, cornerRadius: 8)
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(awaitingGeneratedOutput ? "生成图片" : imageCollectionTitle)
                                    .modifier(ToolChatTypeface(size: 13))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if (collapsedImagesAreExcludedFromHistory && !imagesExpanded) || generatedOutputHeader {
                                    Text(generatedOutputHeader ? generatedHistoryLabel : L10n.lookup("不随历史发送"))
                                        .modifier(ToolChatTypeface(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(imagesExpanded ? 180 : 0))
                        }
                        .padding(6)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(Color.primary.opacity(0.05))
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .stroke(Color.primary.opacity(0.07), lineWidth: 0.7)
                        }
                    }
                    .buttonStyle(.plain)
                    .contentShape(
                        .interaction,
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .zIndex(1)
                    .disabled(awaitingGeneratedOutput)
                    .accessibilityLabel(imagesExpanded ? L10n.format("收起%@", [String(describing: imageCollectionTitle)]) : L10n.format("展开%@", [String(describing: imageCollectionTitle)]))
                    .accessibilityValue(
                        generatedOutputHeader ? generatedHistoryLabel : collapsedImagesAreExcludedFromHistory && !imagesExpanded
                            ? L10n.lookup("已折叠，不随历史发送")
                            : (imagesExpanded ? L10n.lookup("已展开") : L10n.lookup("已折叠"))
                    )
                }

                if generatedOutputHeader, imagesExpanded, !awaitingGeneratedOutput, let id = generatedMessageID {
                    let selected = optedIn && model.preferences.resendHistoricalImages
                    Button {
                        guard DrawerInlineActionTapGate.allowsAction else { return }
                        model.setGeneratedHistory(!selected, messageID: id)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 18))
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                            Text("随历史发送")
                                .modifier(ToolChatTypeface(size: 14))
                        }
                        .frame(minWidth: 136, minHeight: 44, alignment: .leading)
                        .padding(.leading, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .zIndex(2)
                    .accessibilityLabel("随历史发送")
                    .accessibilityValue(selected ? "已选" : "未选")
                    .accessibilityIdentifier("preview.generated.history")
                    .disabled(!model.preferences.resendHistoricalImages)
                    if !model.preferences.resendHistoricalImages {
                        Text("已关闭「持续发送历史图片」")
                            .modifier(ToolChatTypeface(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                if !collapsesImages || imagesExpanded {
                    if scrollsMultipleImagesHorizontally && gridImages.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 8) {
                                ForEach(Array(gridImages.enumerated()), id: \.element.id) { index, attachment in
                                    Button {
                                        guard DrawerInlineActionTapGate.allowsAction else { return }
                                        model.messageImagePreview = MessageImagePreviewPresentation(
                                            images: gridImages,
                                            initialIndex: index,
                                            thumbnailSize: imageTileSize
                                        )
                                    } label: {
                                        messageImageThumbnail(
                                            attachment,
                                            size: imageTileSize,
                                            cornerRadius: 10
                                        )
                                    }
                                    .buttonStyle(MessageImageThumbnailButtonStyle())
                                    .contentShape(
                                        .interaction,
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                                    .accessibilityLabel(L10n.format("打开第 %@ 张图片，共 %@ 张", [String(describing: index + 1), String(describing: gridImages.count)]))
                                }
                            }
                            .background(DrawerHorizontalScrollProbe())
                        }
                        .frame(
                            width: imageTileSize * 2 + 8,
                            height: imageTileSize,
                            alignment: .trailing
                        )
                        .allowsHitTesting(!collapsesImages || imagesExpanded)
                        .transition(.opacity)
                    } else {
                        ForEach(Array(imageRows.enumerated()), id: \.offset) { _, row in
                            HStack(spacing: 8) {
                                ForEach(row) { attachment in
                                    if let index = gridImages.firstIndex(where: { $0.id == attachment.id }) {
                                        Button {
                                            guard DrawerInlineActionTapGate.allowsAction else { return }
                                            model.messageImagePreview = MessageImagePreviewPresentation(
                                                images: gridImages,
                                                initialIndex: index,
                                                thumbnailSize: imageTileSize
                                            )
                                        } label: {
                                            messageImageThumbnail(
                                                attachment,
                                                size: imageTileSize,
                                                cornerRadius: 10
                                            )
                                        }
                                        .buttonStyle(MessageImageThumbnailButtonStyle())
                                        .contentShape(
                                            .interaction,
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        )
                                        .accessibilityLabel(L10n.format("打开第 %@ 张图片，共 %@ 张", [String(describing: index + 1), String(describing: gridImages.count)]))
                                    }
                                }
                            }
                        }
                        .allowsHitTesting(!collapsesImages || imagesExpanded)
                        .transition(.opacity)
                    }
                }
            }
            ForEach(files) { attachment in
                if attachment.metadata["source"] == ReplyFileRequest.source, let generatedMessageID {
                    fileLabel(attachment).modifier(ReplyFileActions(attachment: attachment, messageID: generatedMessageID))
                } else if attachment.isGeneratedReplyFile, let name = attachment.fileName,
                          ReplyFileReading.supports(name), (try? ReplyFileRequest.safeName(name)) != nil {
                    fileLabel(attachment).modifier(ReplyFileActions(attachment: attachment, messageID: nil))
                } else if attachment.isGeneratedReplyFile {
                    fileLabel(attachment).modifier(AttachmentFilePreview(attachment: attachment))
                } else if DocumentAttachmentReader.supports(attachment), let sourceMessageID {
                    DocumentAttachmentButton(attachment: attachment, messageID: sourceMessageID) {
                        fileLabel(attachment)
                    }
                } else {
                    fileLabel(attachment).modifier(AttachmentFilePreview(attachment: attachment))
                }
            }
        }
        .onChange(of: imageIDs) { oldIDs, newIDs in
            guard collapsesImages, oldIDs != newIDs else { return }
            imagesExpanded = false
        }
    }

    private func fileLabel(_ attachment: MessageAttachment) -> some View {
        HStack(spacing: 7) {
            Image(systemName: "doc.fill").font(.system(size: 14)).foregroundStyle(Color.accentColor)
            Text(attachment.fileName ?? L10n.lookup("文件")).font(.system(size: 13)).lineLimit(1).truncationMode(.middle)
            if attachment.metadata["source"] == ReplyFileRequest.source && !attachment.includesReplyFileContent {
                Image(systemName: "eye.slash").font(.caption2)
                    .accessibilityLabel(L10n.lookup("已从上下文排除"))
            }
            if DocumentOptions(metadata: attachment.metadata).textOnly { Image(systemName: "text.alignleft").font(.caption2) }
        }
        .padding(.horizontal, 11).frame(height: 34)
        .background(Capsule().fill(Color.primary.opacity(0.05)))
    }

    private func messageImageThumbnail(
        _ attachment: MessageAttachment,
        size: CGFloat,
        cornerRadius: CGFloat
    ) -> some View {
        MessageImageThumbnail(
            url: attachment.localURL,
            size: size,
            cornerRadius: cornerRadius
        )
    }
}

struct MessageImagePreviewPresentation: Identifiable {
    let id = UUID()
    let images: [MessageAttachment]
    let initialIndex: Int
    let thumbnailSize: CGFloat
}

private struct MessageImageThumbnailRequest: Sendable {
    let url: URL
    let maximumPixelSize: CGFloat
    let scale: CGFloat

    var key: String {
        "\(url.path)#\(Int(maximumPixelSize.rounded()))"
    }
}

private struct MessageImageThumbnail: View {
    let url: URL?
    let size: CGFloat
    let cornerRadius: CGFloat
    var showsLoadingIndicator = false

    @State private var result: Result?

    private struct Result {
        let key: String
        let image: UIImage?
    }

    var body: some View {
        let scale = UIScreen.main.scale
        let request = url.map {
            MessageImageThumbnailRequest(
                url: $0,
                maximumPixelSize: max(size * scale, size),
                scale: scale
            )
        }
        let currentResult = result?.key == request?.key ? result : nil
        let image = request.flatMap { MessageImageThumbnailCache.cachedImage(for: $0) }
            ?? currentResult?.image

        thumbnail(image: image, failed: request == nil || (currentResult != nil && image == nil))
            .task(id: request?.key) {
                guard let request else { return }
                let image = await MessageImageThumbnailCache.image(for: request)
                guard !Task.isCancelled else { return }
                // A reused thumbnail may now represent another URL or size.
                // Keep the result associated with the request that produced it.
                result = Result(key: request.key, image: image)
            }
    }

    @ViewBuilder
    private func thumbnail(image: UIImage?, failed: Bool) -> some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 0.7)
                }
        } else {
            ZStack {
                Color.primary.opacity(0.06)
                if failed {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(.secondary)
                } else if showsLoadingIndicator {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.secondary)
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }
}

@MainActor
private enum MessageImageThumbnailCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 80
        return cache
    }()

    // Only visible thumbnail tasks enqueue work. Serial decoding bounds peak
    // image-processing work; views sharing a key also share the pending request.
    private static let decodingQueue = DispatchQueue(
        label: "com.mocca.message-thumbnail-decoding",
        qos: .userInitiated
    )
    private static var inFlight: [String: Task<UIImage?, Never>] = [:]

    static func cachedImage(for request: MessageImageThumbnailRequest) -> UIImage? {
        cache.object(forKey: request.key as NSString)
    }

    static func image(for request: MessageImageThumbnailRequest) async -> UIImage? {
        guard !Task.isCancelled else { return nil }
        if let cached = cachedImage(for: request) { return cached }
        if let pending = inFlight[request.key] { return await pending.value }

        let pending = Task { @MainActor in
            let cgImage = await withCheckedContinuation { continuation in
                decodingQueue.async {
                    let image = autoreleasepool { decode(request) }
                    continuation.resume(returning: image)
                }
            }
            let image = cgImage.map {
                UIImage(cgImage: $0, scale: request.scale, orientation: .up)
            }
            if let image, let cgImage {
                cache.setObject(
                    image,
                    forKey: request.key as NSString,
                    cost: cgImage.bytesPerRow * cgImage.height
                )
            }
            inFlight[request.key] = nil
            return image
        }
        inFlight[request.key] = pending
        // A disappearing view cancels its own result publication, not another
        // view's shared decode. The completed thumbnail remains reusable.
        return await pending.value
    }

    nonisolated private static func decode(_ request: MessageImageThumbnailRequest) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(request.url as CFURL, nil) else { return nil }
        return attachmentBitmap(from: source, maximumPixelSize: request.maximumPixelSize)
    }
}

private func attachmentBitmap(from source: CGImageSource, maximumPixelSize: CGFloat) -> CGImage? {
    CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
        kCGImageSourceShouldCacheImmediately: true
    ] as CFDictionary)
}

private struct MessageImageThumbnailButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .opacity(configuration.isPressed ? 0.92 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

extension View {
    func messageImagePreview(_ selection: Binding<MessageImagePreviewPresentation?>) -> some View {
        background {
            if let presentation = selection.wrappedValue {
                MessageImagePreviewPresenter(presentation: presentation) {
                    selection.wrappedValue = nil
                }
                .id(presentation.id)
                .allowsHitTesting(false)
            }
        }
    }
}

private struct MessageImagePreviewPresenter: UIViewControllerRepresentable {
    let presentation: MessageImagePreviewPresentation
    let onDismiss: () -> Void

    func makeUIViewController(context: Context) -> Host {
        Host(presentation: presentation, onDismiss: onDismiss)
    }

    func updateUIViewController(_ host: Host, context: Context) {}

    final class Host: UIViewController {
        private let items: [GalleryItem]
        private let selectedIndex: Int?
        private let onDismiss: () -> Void
        private var didPresent = false

        init(presentation: MessageImagePreviewPresentation, onDismiss: @escaping () -> Void) {
            let selectedID = presentation.images.indices.contains(presentation.initialIndex)
                ? presentation.images[presentation.initialIndex].id : nil
            items = presentation.images.compactMap { GalleryItem($0, thumbnailSize: presentation.thumbnailSize) }
            selectedIndex = items.firstIndex { $0.id == selectedID }
            self.onDismiss = onDismiss
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !didPresent else { return }
            didPresent = true
            guard let selectedIndex else {
                let alert = UIAlertController(title: L10n.lookup("图片无法读取"), message: nil, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: L10n.lookup("好"), style: .default) { [weak self] _ in
                    self?.onDismiss()
                })
                present(alert, animated: true)
                return
            }
            let gallery = AttachmentImageGallery(items: items, selectedIndex: selectedIndex, onDismiss: onDismiss)
            // Keep the reading surface mounted. Re-entering the chat normally positions it at the newest message.
            gallery.modalPresentationStyle = .overFullScreen
            gallery.modalPresentationCapturesStatusBarAppearance = true
            gallery.modalTransitionStyle = .crossDissolve
            present(gallery, animated: true)
        }
    }
}

private final class GalleryItem: NSObject, QLPreviewItem {
    let id: UUID
    let url: URL
    let title: String
    let thumbnailRequest: MessageImageThumbnailRequest
    var previewItemURL: URL? { url }
    var previewItemTitle: String? { title }

    @MainActor init?(_ attachment: MessageAttachment, thumbnailSize: CGFloat) {
        guard let url = attachment.localURL, url.isFileURL,
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        id = attachment.id
        self.url = url
        let scale = UIScreen.main.scale
        thumbnailRequest = MessageImageThumbnailRequest(url: url, maximumPixelSize: thumbnailSize * scale, scale: scale)
        if let name = attachment.fileName, !name.isEmpty,
           UUID(uuidString: (name as NSString).deletingPathExtension) == nil {
            title = name
        } else {
            title = L10n.lookup("图片")
        }
    }
}

private final class AttachmentImageGallery: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate,
    UIGestureRecognizerDelegate, QLPreviewControllerDataSource, @MainActor QLPreviewControllerDelegate {
    private let items: [GalleryItem]
    private var index: Int
    private let onDismiss: () -> Void
    private let flow = UICollectionViewFlowLayout()
    private lazy var pages = UICollectionView(frame: .zero, collectionViewLayout: flow)
    private let backdrop = UIView()
    private let controls = UIView()
    private let counter = UILabel()
    private let more = UIButton(type: .system)
    private lazy var pull = UIPanGestureRecognizer(target: self, action: #selector(dragPhoto(_:)))
    private var viewportSize = CGSize.zero
    private var closing = false

    init(items: [GalleryItem], selectedIndex: Int, onDismiss: @escaping () -> Void) {
        self.items = items
        self.index = selectedIndex
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var prefersStatusBarHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "imageGallery"
        backdrop.backgroundColor = .black
        view.addSubview(backdrop)
        flow.scrollDirection = .horizontal
        flow.minimumLineSpacing = 0
        flow.minimumInteritemSpacing = 0
        pages.backgroundColor = .clear
        pages.isPagingEnabled = true
        pages.showsHorizontalScrollIndicator = false
        pages.contentInsetAdjustmentBehavior = .never
        pages.isPrefetchingEnabled = false
        pages.isScrollEnabled = items.count > 1
        pages.panGestureRecognizer.maximumNumberOfTouches = 1
        pages.register(GalleryPhotoCell.self, forCellWithReuseIdentifier: "photo")
        pages.dataSource = self
        pages.delegate = self
        view.addSubview(pages)

        pull.maximumNumberOfTouches = 1
        pull.delegate = self
        pages.addGestureRecognizer(pull)
        pages.panGestureRecognizer.require(toFail: pull)

        let close = UIButton(type: .system)
        configure(close, symbol: "xmark", label: L10n.lookup("关闭图片"), id: "imageGallery.close")
        close.addAction(UIAction { [weak self] _ in self?.finish() }, for: .touchUpInside)
        configure(more, symbol: "ellipsis", label: L10n.lookup("更多"), id: "imageGallery.more")
        more.showsMenuAsPrimaryAction = true
        more.menu = UIMenu(children: [
            UIAction(title: L10n.lookup("分享"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in
                self?.share()
            },
            UIAction(title: L10n.lookup("系统快速查看"), image: UIImage(systemName: "eye")) { [weak self] _ in
                self?.showQuickLook()
            }
        ])
        counter.font = .monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
        counter.textAlignment = .center
        counter.textColor = .white
        counter.accessibilityIdentifier = "imageGallery.page"
        controls.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(controls)
        for element in [close, counter, more] {
            element.translatesAutoresizingMaskIntoConstraints = false
            controls.addSubview(element)
        }
        NSLayoutConstraint.activate([
            controls.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            controls.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            controls.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            controls.heightAnchor.constraint(equalToConstant: 44),
            close.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            more.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            counter.centerXAnchor.constraint(equalTo: controls.centerXAnchor),
            counter.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            close.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            more.centerYAnchor.constraint(equalTo: controls.centerYAnchor)
        ])
        updateCounter()
    }

    private func configure(_ button: UIButton, symbol: String, label: String, id: String) {
        button.setImage(UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)), for: .normal)
        button.tintColor = .white
        button.backgroundColor = UIColor(white: 0.16, alpha: 0.76)
        button.layer.cornerRadius = 22
        button.accessibilityLabel = label
        button.accessibilityIdentifier = id
        NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: 44), button.heightAnchor.constraint(equalToConstant: 44)])
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Dragging transforms the pager; only a real viewport resize changes its layout.
        let size = view.bounds.size
        guard size != viewportSize, size.width > 0, size.height > 0 else { return }
        viewportSize = size
        backdrop.frame = view.bounds
        pages.bounds.size = size
        pages.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        flow.itemSize = size
        pages.layoutIfNeeded()
        pages.setContentOffset(CGPoint(x: CGFloat(index) * size.width, y: 0), animated: false)
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueReusableCell(withReuseIdentifier: "photo", for: path)
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt path: IndexPath) {
        (cell as? GalleryPhotoCell)?.display(items[path.item], in: self)
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt path: IndexPath) {
        (cell as? GalleryPhotoCell)?.endDisplaying()
    }

    private var currentCell: GalleryPhotoCell? {
        pages.cellForItem(at: IndexPath(item: index, section: 0)) as? GalleryPhotoCell
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settlePage() }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settlePage() }
    }
    private func settlePage() {
        guard pages.bounds.width > 0 else { return }
        index = min(items.count - 1, max(0, Int((pages.contentOffset.x / pages.bounds.width).rounded())))
        updateCounter()
        if let cell = currentCell { zoomDidChange(in: cell) }
    }
    private func updateCounter() {
        counter.text = items.count > 1 ? "\(index + 1) / \(items.count)" : nil
        pages.accessibilityValue = counter.text
    }

    fileprivate func zoomDidChange(in cell: GalleryPhotoCell) {
        guard cell === currentCell else { return }
        let canPage = items.count > 1 && cell.atFit
        if pages.isScrollEnabled != canPage { pages.isScrollEnabled = canPage }
    }

    fileprivate func toggleControls() { controls.isHidden.toggle() }

    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        guard recognizer === pull, !closing, !pages.isDecelerating, currentCell?.atFit == true else { return false }
        let velocity = pull.velocity(in: view)
        return velocity.y > abs(velocity.x) * 1.15
    }

    @objc private func dragPhoto(_ recognizer: UIPanGestureRecognizer) {
        let distance = max(0, recognizer.translation(in: view).y)
        switch recognizer.state {
        case .began, .changed:
            applyPull(distance)
        case .ended:
            if distance >= 110 || (distance >= 32 && recognizer.velocity(in: view).y >= 700) {
                finish()
            } else { cancelPull() }
        case .failed, .cancelled:
            cancelPull()
        default: break
        }
    }

    private func applyPull(_ distance: CGFloat) {
        let progress = min(1, distance / max(1, view.bounds.height * 0.6))
        pages.transform = CGAffineTransform(translationX: 0, y: distance)
        backdrop.alpha = 1 - progress
        controls.alpha = 1 - min(1, progress * 2)
    }

    private func cancelPull() {
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.22, delay: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
            self.applyPull(0)
        }
    }

    private func finish() {
        guard !closing else { return }
        closing = true
        dismiss(animated: !UIAccessibility.isReduceMotionEnabled, completion: onDismiss)
    }

    private func share() {
        let sheet = UIActivityViewController(activityItems: [items[index].url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = more
        sheet.popoverPresentationController?.sourceRect = more.bounds
        present(sheet, animated: true)
    }

    fileprivate func showQuickLook() {
        let preview = QLPreviewController()
        preview.dataSource = self
        preview.delegate = self
        preview.currentPreviewItemIndex = index
        preview.modalPresentationStyle = .overFullScreen
        present(preview, animated: true)
    }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { items.count }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { items[index] }

    func previewControllerWillDismiss(_ controller: QLPreviewController) {
        let selected = controller.currentPreviewItemIndex
        guard items.indices.contains(selected), selected != index else { return }
        index = selected
        pages.setContentOffset(CGPoint(x: CGFloat(index) * viewportSize.width, y: 0), animated: false)
        updateCounter()
        if let cell = currentCell { zoomDidChange(in: cell) }
    }

    override func accessibilityPerformEscape() -> Bool { finish(); return true }
}

private final class GalleryPhotoCell: UICollectionViewCell, UIScrollViewDelegate {
    private let photo = UIImageView()
    private lazy var scroll = MessageImageScrollView(imageView: photo)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let openOriginal = UIButton(type: .system)
    private weak var gallery: AttachmentImageGallery?
    private var load: Task<Void, Never>?
    private var itemID: UUID?
    private var pinching = false

    var atFit: Bool { !pinching && !scroll.isZoomBouncing && scroll.zoomScale <= scroll.minimumZoomScale + 0.01 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        scroll.frame = contentView.bounds
        scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.backgroundColor = .clear
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 6
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.panGestureRecognizer.isEnabled = false
        scroll.delegate = self
        contentView.addSubview(scroll)
        photo.contentMode = .scaleAspectFit
        photo.isAccessibilityElement = true
        photo.accessibilityIdentifier = "imageGallery.image"
        scroll.addSubview(photo)
        let tap = UITapGestureRecognizer(target: self, action: #selector(singleTap))
        let twice = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
        twice.numberOfTapsRequired = 2
        tap.require(toFail: twice)
        scroll.addGestureRecognizer(tap)
        scroll.addGestureRecognizer(twice)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        var action = UIButton.Configuration.filled()
        action.title = L10n.lookup("系统快速查看")
        action.baseBackgroundColor = UIColor(white: 0.16, alpha: 0.86)
        action.baseForegroundColor = .white
        action.cornerStyle = .capsule
        openOriginal.configuration = action
        openOriginal.addAction(UIAction { [weak self] _ in self?.gallery?.showQuickLook() }, for: .touchUpInside)
        for control in [spinner, openOriginal] {
            control.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(control)
            NSLayoutConstraint.activate([control.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
                                         control.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)])
        }
        openOriginal.isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func display(_ item: GalleryItem, in gallery: AttachmentImageGallery) {
        self.gallery = gallery
        guard itemID != item.id else { return }
        itemID = item.id
        photo.accessibilityLabel = item.title
        openOriginal.isHidden = true
        photo.image = MessageImageThumbnailCache.cachedImage(for: item.thumbnailRequest)
        scroll.imageDidChange()
        if photo.image == nil { spinner.startAnimating() }
        load?.cancel()
        load = Task { [weak self, url = item.url, id = item.id] in
            let image = await GalleryImageLoader.shared.image(at: url)
            guard !Task.isCancelled, let self, itemID == id else { return }
            spinner.stopAnimating()
            if let image {
                // Replacing the thumbnail preserves any zoom or pan already in progress.
                photo.image = image
                scroll.setNeedsLayout()
            } else {
                openOriginal.isHidden = false
            }
        }
    }

    func endDisplaying() {
        load?.cancel()
        spinner.stopAnimating()
        load = nil
        itemID = nil
        gallery = nil
        pinching = false
        photo.image = nil
        scroll.imageDidChange()
        scroll.panGestureRecognizer.isEnabled = false
    }

    @objc private func singleTap() { gallery?.toggleControls() }

    @objc private func doubleTap(_ tap: UITapGestureRecognizer) {
        guard photo.image != nil else { return }
        if !atFit {
            scroll.setZoomScale(scroll.minimumZoomScale, animated: true)
        } else {
            let point = tap.location(in: photo)
            guard photo.bounds.contains(point) else { return }
            let size = CGSize(width: scroll.bounds.width / 3, height: scroll.bounds.height / 3)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { photo.image == nil ? nil : photo }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        pinching = true
        gallery?.zoomDidChange(in: self)
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        scroll.centerImage()
        let canPan = scroll.zoomScale > scroll.minimumZoomScale + 0.01
        if scroll.panGestureRecognizer.isEnabled != canPan {
            scroll.panGestureRecognizer.isEnabled = canPan
            gallery?.zoomDidChange(in: self)
        }
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        pinching = false
        gallery?.zoomDidChange(in: self)
    }
}

private actor GalleryImageLoader {
    static let shared = GalleryImageLoader()

    func image(at url: URL) -> UIImage? {
        guard !Task.isCancelled else { return nil }
        return autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  CGImageSourceGetCount(source) == 1 else { return nil }
            guard let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = (info[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
                  let height = (info[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
                  width > 0, height > 0 else { return nil }
            // Bound the decoded bitmap, keeping long screenshots at their original detail when they fit.
            let scale = min(1, sqrt(16_777_216 / (width * height)))
            let longestSide = max(1, floor(max(width, height) * scale))
            guard let cg = attachmentBitmap(from: source, maximumPixelSize: longestSide) else { return nil }
            return UIImage(cgImage: cg)
        }
    }
}

@MainActor
private final class MessageImageScrollView: UIScrollView {
    let hostedImageView: UIImageView

    init(imageView: UIImageView) {
        hostedImageView = imageView
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutImageAtMinimumScaleIfNeeded()
        centerImage()
    }

    func imageDidChange() {
        if zoomScale != minimumZoomScale {
            setZoomScale(minimumZoomScale, animated: false)
        }
        setNeedsLayout()
    }

    func centerImage() {
        let horizontalInset = max((bounds.width - contentSize.width) / 2, 0)
        let verticalInset = max((bounds.height - contentSize.height) / 2, 0)
        let inset = UIEdgeInsets(
            top: verticalInset,
            left: horizontalInset,
            bottom: verticalInset,
            right: horizontalInset
        )
        if contentInset != inset { contentInset = inset }
    }

    private func layoutImageAtMinimumScaleIfNeeded() {
        guard bounds.width > 0,
              bounds.height > 0,
              zoomScale <= minimumZoomScale + 0.001,
              !isZooming,
              !isZoomBouncing,
              let imageSize = hostedImageView.image?.size,
              imageSize.width > 0,
              imageSize.height > 0 else {
            return
        }

        let fitScale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let fittedSize = CGSize(
            width: max(imageSize.width * fitScale, 1),
            height: max(imageSize.height * fitScale, 1)
        )
        guard abs(hostedImageView.bounds.width - fittedSize.width) > 0.5
                || abs(hostedImageView.bounds.height - fittedSize.height) > 0.5 else {
            return
        }

        hostedImageView.transform = .identity
        hostedImageView.frame = CGRect(origin: .zero, size: fittedSize)
        contentSize = fittedSize
    }
}

extension AppModel {
    /// Capture the draft owner and reserve slots before the first asynchronous
    /// load. Switching chats or removing a placeholder never redirects a paste.
    func addPastedImages(_ providers: [NSItemProvider], for conversationID: UUID) {
        let ids = beginPendingImages(count: providers.count, for: conversationID)
        guard !ids.isEmpty else { return }
        Task {
            for (id, provider) in zip(ids, providers) {
                guard canPreparePendingImage(id, for: conversationID) else { continue }
                let type = provider.registeredTypeIdentifiers.first {
                    UTType($0)?.conforms(to: .image) == true
                } ?? UTType.image.identifier
                let data: Data? = await withCheckedContinuation { completion in
                    provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                        completion.resume(returning: data)
                    }
                }
                if let data {
                    await preparePendingImage(data, id: id, for: conversationID)
                } else {
                    finishPendingImageFailure(id, for: conversationID)
                }
            }
        }
    }
}

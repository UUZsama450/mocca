import XCTest
@testable import Mocca

@MainActor
final class PastedTextPreparationTests: XCTestCase {
    private func makeChat() throws -> (AppModel, UUID) {
        guard Bundle.main.bundleIdentifier == "com.mocca.lab.nativehistorystore" else {
            throw XCTSkip("Requires the isolated synthetic storage host")
        }
        let model = AppModel()
        let chat = Conversation(title: "Synthetic paste", assistantID: model.currentAssistantID.uuidString)
        let row = ChatMessage(conversationID: chat.id, role: .user, text: "original")
        let seed = ConversationSnapshot(conversations: [chat], messagesByConversation: [chat.id: [row]])
        _ = try model.restoreBackup(settings: nil, snapshot: seed, mode: .merge, restoredFileCount: 0)
        model.selectConversation(chat.id)
        return (model, chat.id)
    }

    /// An actual competing commit makes the model's next save fail. Seeing this
    /// exact row afterwards proves retry loaded the new authoritative generation.
    private func requireReload(_ model: AppModel, _ chat: UUID) throws -> UUID {
        let writer = try ConversationStore()
        guard case .loaded(var snapshot) = try writer.load() else {
            throw NSError(domain: "ExpectedSyntheticPrimary", code: 1)
        }
        let row = ChatMessage(conversationID: chat, role: .assistant, text: "other writer")
        snapshot.messagesByConversation[chat, default: []].append(row)
        try writer.save(snapshot)
        model.renameConversation(chat, title: "stale edit")
        XCTAssertFalse(model.messagesByConversation[chat]!.contains { $0.id == row.id })
        return row.id
    }

    private func orphanFile() throws -> URL {
        let url = try AttachmentStore.directory().appendingPathComponent(UUID().uuidString + ".txt")
        try Data("unreferenced".utf8).write(to: url)
        return url
    }

    func testReloadBetweenTXTWriteAndDraftPublicationPreservesExactContent() async throws {
        let (model, chat) = try makeChat()
        let winningRow = try requireReload(model, chat)
        let folder = try AttachmentStore.directory()
        let fm = FileManager.default
        let before = Set(try fm.contentsOfDirectory(atPath: folder.path))
        let text = "原文\r\n🌙\u{FEFF}" + String(repeating: "行末不截断\n", count: 500)
        var reloaded = false
        let published = try await model.addPendingPastedText(text, for: chat) {
            // This predicate runs a second time after real I/O, while the draft is still empty.
            if !reloaded, let names = try? fm.contentsOfDirectory(atPath: folder.path),
               let newTXT = Set(names).subtracting(before).first(where: { $0.hasSuffix("_pasted.txt") }) {
                reloaded = true
                let file = folder.appendingPathComponent(newTXT)
                XCTAssertEqual(try? Data(contentsOf: file), Data(text.utf8))
                XCTAssertTrue(model.composerPendingAttachments(for: chat).isEmpty)
                model.retryConversationStoreLoadIfNeeded()
                XCTAssertTrue(model.messagesByConversation[chat]!.contains { $0.id == winningRow })
                XCTAssertEqual(try? Data(contentsOf: file), Data(text.utf8))
            }
            return model.selectedConversationID == chat
        }
        XCTAssertTrue(reloaded)
        XCTAssertTrue(published)
        let attachment = try XCTUnwrap(model.composerPendingAttachments(for: chat).last)
        let readBack = try await AttachmentStore.readPastedTextContent(of: attachment)
        XCTAssertEqual(Data(readBack.utf8), Data(text.utf8))
        model.removePendingAttachment(attachment.id)
        XCTAssertFalse(fm.fileExists(atPath: try XCTUnwrap(attachment.localURL).path))
    }

    func testOverlappingPreparationsProtectTheRemainingTXTUntilCancellation() async throws {
        let (model, chat) = try makeChat()
        let reached = expectation(description: "first real TXT exists before publication")
        var parked: CheckedContinuation<Void, Never>?
        var waitingAttachment: MessageAttachment?
        model.didPreparePastedTextForTesting = { attachment in
            guard waitingAttachment == nil else { return }
            waitingAttachment = attachment
            await withCheckedContinuation { continuation in
                parked = continuation
                reached.fulfill()
            }
        }
        let first = Task { @MainActor in
            try await model.addPendingPastedText("first pending paste", for: chat) { true }
        }
        defer {
            first.cancel()
            parked?.resume()
            model.didPreparePastedTextForTesting = nil
        }
        await fulfillment(of: [reached], timeout: 5)
        let waiting = try XCTUnwrap(waitingAttachment)
        let file = try XCTUnwrap(waiting.localURL)
        let second = "second paste, published first"
        let published = try await model.addPendingPastedText(second, for: chat) { true }
        XCTAssertTrue(published)
        let activeDraft = try XCTUnwrap(model.composerPendingAttachments(for: chat).last)
        let orphan = try orphanFile()
        defer { try? FileManager.default.removeItem(at: orphan) }

        let added = try requireReload(model, chat)
        model.retryConversationStoreLoadIfNeeded()
        XCTAssertTrue(model.messagesByConversation[chat]!.contains { $0.id == added })
        XCTAssertEqual(try Data(contentsOf: file), Data("first pending paste".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        // A newly initialized reader shares this directory and also uses the protected unlink path.
        _ = AppModel()
        XCTAssertEqual(try Data(contentsOf: file), Data("first pending paste".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))

        first.cancel()
        parked?.resume()
        parked = nil
        let cancelledPublished = try await first.value
        XCTAssertFalse(cancelledPublished)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertEqual(model.composerPendingAttachments(for: chat).map(\.id), [activeDraft.id])
        let contents = try await AttachmentStore.readPastedTextContent(of: activeDraft)
        XCTAssertEqual(contents, second)

        let last = try requireReload(model, chat)
        model.retryConversationStoreLoadIfNeeded()
        XCTAssertTrue(model.messagesByConversation[chat]!.contains { $0.id == last })
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        let afterReload = try await AttachmentStore.readPastedTextContent(of: activeDraft)
        XCTAssertEqual(afterReload, second)
        model.removePendingAttachment(activeDraft.id)
    }

    func testAWriteErrorReleasesPreparationAndTheNextReloadCanCollectOrphans() async throws {
        let (model, chat) = try makeChat()
        let fm = FileManager.default
        let folder = try AttachmentStore.directory()
        let preserved = folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        do {
            try fm.moveItem(at: folder, to: preserved)
            defer {
                if fm.fileExists(atPath: folder.path) { XCTAssertNoThrow(try fm.removeItem(at: folder)) }
                XCTAssertNoThrow(try fm.moveItem(at: preserved, to: folder))
            }
            // A regular file at the expected directory path forces the real writer to throw.
            try Data("test only".utf8).write(to: folder)
            do {
                _ = try await model.addPendingPastedText("cannot write", for: chat) { true }
                XCTFail("The invalid attachment directory unexpectedly accepted a TXT")
            } catch {
                XCTAssertEqual(error as? PastedTextAttachmentError, .unableToSave)
            }
        }
        XCTAssertTrue(model.composerPendingAttachments(for: chat).isEmpty)
        let orphan = try orphanFile()
        defer { try? fm.removeItem(at: orphan) }
        let added = try requireReload(model, chat)
        model.retryConversationStoreLoadIfNeeded()
        XCTAssertTrue(model.messagesByConversation[chat]!.contains { $0.id == added })
        XCTAssertFalse(fm.fileExists(atPath: orphan.path))
    }
}

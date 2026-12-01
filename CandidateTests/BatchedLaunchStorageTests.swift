import CryptoKit
import SQLite3
import XCTest
@testable import Mocca

final class BatchedLaunchStorageTests: XCTestCase {
    private let stamp = Date(timeIntervalSince1970: 1_780_000_000)

    private func directory() throws -> URL {
        let value = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: value) }
        return value
    }

    private func fixture() -> ConversationSnapshot {
        var value = ConversationSnapshot(createdAt: stamp, updatedAt: stamp)
        for (group, count) in [654, 1, 0, 257].enumerated() {
            let chat = Conversation(title: "history \(group)", createdAt: stamp, updatedAt: stamp)
            value.conversations.append(chat)
            value.messagesByConversation[chat.id] = (0..<count).map { index in
                ChatMessage(conversationID: chat.id, role: index.isMultiple(of: 2) ? .user : .assistant,
                            text: index == 300 ? String(repeating: "界", count: 710_000) : "row \(index) 🐈",
                            createdAt: stamp, updatedAt: stamp)
            }
        }
        return value
    }

    func testAllGroupsOrderedAcrossBatchesAndFirstSave() throws {
        let dir = try directory()
        let asset = try AttachmentStore.directory().appendingPathComponent(UUID().uuidString + ".jpg")
        let bytes = Data("persisted attachment fixture".utf8)
        try bytes.write(to: asset)
        defer { try? FileManager.default.removeItem(at: asset) }
        var expected = fixture()
        let chat = expected.conversations[0].id
        expected.messagesByConversation[chat]![523].attachments = [MessageAttachment(kind: .image, localURL: asset)]
        try ConversationStore(directoryURL: dir).save(expected)
        let store = try ConversationStore(directoryURL: dir)
        guard case .loaded(let loaded) = try store.load() else { return XCTFail("Expected primary") }
        XCTAssertEqual(loaded.conversations, expected.conversations)
        XCTAssertEqual(loaded.messagesByConversation, expected.messagesByConversation)
        var next = loaded
        next.messagesByConversation[chat]!.append(ChatMessage(conversationID: chat, role: .user, text: "first send", createdAt: stamp, updatedAt: stamp))
        try store.save(next)
        guard case .loaded(let reopened) = try ConversationStore(directoryURL: dir).load() else { return XCTFail("Expected primary") }
        XCTAssertEqual(reopened.messagesByConversation, next.messagesByConversation)
        XCTAssertEqual(try Data(contentsOf: asset), bytes)
    }

    func testLateCorruptionFallsBackAndFutureSchemaIsRefused() throws {
        for useFutureSchema in [false, true] {
            let dir = try directory()
            let expected = fixture()
            let id = expected.conversations[0].id
            let late = try XCTUnwrap(expected.messagesByConversation[id]?.last)
            let store = try ConversationStore(directoryURL: dir)
            try store.save(expected)
            var newer = expected
            newer.messagesByConversation[id]![0].text = "newer generation"
            try store.save(newer)
            let dbURL = dir.appendingPathComponent("conversations_records.sqlite")
            var raw: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(dbURL.path, &raw, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
            let key = "m:\(late.id)"
            if useFutureSchema {
                var future = late
                future.schemaVersion = ConversationStore.currentSchemaVersion + 1
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(future)
                let value = data.map { String(format: "%02x", $0) }.joined()
                let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                XCTAssertEqual(sqlite3_exec(raw, "UPDATE records SET value=X'\(value)',hash=X'\(sha)' WHERE key='\(key)'", nil, nil, nil), SQLITE_OK)
            } else {
                XCTAssertEqual(sqlite3_exec(raw, "UPDATE records SET hash=X'00' WHERE key='\(key)'", nil, nil, nil), SQLITE_OK)
            }
            XCTAssertEqual(sqlite3_changes(raw), 1)
            XCTAssertEqual(sqlite3_close(raw), SQLITE_OK)
            let reopened = try ConversationStore(directoryURL: dir)
            if useFutureSchema {
                XCTAssertThrowsError(try reopened.load()) { error in
                    guard case ConversationStoreError.unsupportedSchemaVersion = error else { return XCTFail("\(error)") }
                }
            } else {
                guard case .recoveredFromBackup(let previous, _) = try reopened.load() else { return XCTFail("Expected independent previous generation") }
                XCTAssertEqual(previous.conversations, expected.conversations)
                XCTAssertEqual(previous.messagesByConversation, expected.messagesByConversation)
            }
        }
    }
}

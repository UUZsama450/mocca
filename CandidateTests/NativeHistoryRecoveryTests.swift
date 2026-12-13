import CryptoKit
import SQLite3
import XCTest
@testable import Mocca

final class NativeHistoryRecoveryTests: XCTestCase {
    private let stamp = Date(timeIntervalSince1970: 1_780_000_000)
    private let databaseName = "conversations_records.sqlite"

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func fixture() -> ConversationSnapshot {
        let c = Conversation(title: "Native history", createdAt: stamp, updatedAt: stamp)
        return ConversationSnapshot(createdAt: stamp, updatedAt: stamp, conversations: [c],
                                    messagesByConversation: [c.id: (0..<5).map {
            ChatMessage(conversationID: c.id, role: $0.isMultiple(of: 2) ? .user : .assistant,
                        text: "Native \($0)", createdAt: stamp, updatedAt: stamp)
        }])
    }

    private func primary(_ result: ConversationStore.LoadResult) throws -> ConversationSnapshot {
        if case .loaded(let value) = result { return value }
        throw NSError(domain: "ExpectedPrimary", code: 1)
    }

    private func execute(_ sql: String, in url: URL) throws {
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            if let handle { sqlite3_close(handle) }
            throw NSError(domain: "OpenFixture", code: 1)
        }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: String(cString: sqlite3_errmsg(handle)), code: 2)
        }
    }

    private func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func databaseFiles(_ dir: URL) throws -> [Data] {
        try [dir, dir.appendingPathComponent("previous-records")].map {
            try Data(contentsOf: $0.appendingPathComponent(databaseName))
        }
    }

    private func damagedStore(in dir: URL, unreadableHeader: Bool) throws -> (ConversationSnapshot, Data) {
        let seed = fixture(), cid = seed.conversations[0].id
        let db = dir.appendingPathComponent(databaseName)
        do {
            let writer = try ConversationStore(directoryURL: dir)
            try writer.save(seed)
            var newer = seed
            newer.messagesByConversation[cid]![0].text += " (later)"
            try writer.save(newer)
        }
        if unreadableHeader {
            try Data("damaged primary".utf8).write(to: db, options: .atomic)
        } else {
            try execute("UPDATE records SET hash=zeroblob(32) WHERE key='layout'", in: db)
        }
        return (seed, try Data(contentsOf: db))
    }

    func testLateRecoveryCannotRemoveANewerMessageAndCanReload() throws {
        for unreadableHeader in [false, true] {
            let dir = try folder()
            let (seed, damaged) = try damagedStore(in: dir, unreadableHeader: unreadableHeader)
            let id = seed.conversations[0].id
            let late = try ConversationStore(directoryURL: dir), first = try ConversationStore(directoryURL: dir)
            guard case .recoveredFromBackup(var older, _) = try late.load(),
                  case .recoveredFromBackup(var saved, _) = try first.load() else { return XCTFail("Expected fallback") }
            XCTAssertEqual(saved.messagesByConversation[id], seed.messagesByConversation[id])
            saved.messagesByConversation[id]![0].text = "keep this newer edit"
            let message = ChatMessage(conversationID: id, role: .user, text: "saved after recovery",
                                      createdAt: stamp, updatedAt: stamp)
            saved.messagesByConversation[id]!.append(message)
            try first.save(saved)
            let files = try databaseFiles(dir)
            let rejected = dir.appendingPathComponent("conversations_records.rejected.sqlite")
            XCTAssertEqual(try Data(contentsOf: rejected), damaged)
            older.messagesByConversation[id]![0].text = "stale edit"
            for _ in 0..<2 {
                XCTAssertThrowsError(try late.save(older, authorizedDestructiveReduction: true)) { error in
                    guard case ConversationStoreError.storedGenerationChanged = error else { return XCTFail("\(error)") }
                }
                XCTAssertEqual(try databaseFiles(dir), files)
                XCTAssertEqual(try Data(contentsOf: rejected), damaged)
            }
            var fresh = try primary(late.load())
            XCTAssertEqual(fresh.messagesByConversation[id], saved.messagesByConversation[id])
            fresh.messagesByConversation[id]![0].text = "edit after explicit reload"
            try late.save(fresh)
            XCTAssertEqual(try primary(ConversationStore(directoryURL: dir).load()).messagesByConversation[id],
                           fresh.messagesByConversation[id])
        }
    }

    func testRecoveryChecksLivePrimaryEvenWhenBackupHasNotAdvanced() throws {
        for futureFormat in [false, true] {
            let dir = try folder()
            let (seed, _) = try damagedStore(in: dir, unreadableHeader: true)
            let late = try ConversationStore(directoryURL: dir)
            guard case .recoveredFromBackup(let recovered, _) = try late.load() else { return XCTFail("Expected fallback") }
            let id = seed.conversations[0].id, other = try folder()
            var newer = seed
            newer.messagesByConversation[id]![0].text = "new primary, same number of messages"
            try ConversationStore(directoryURL: other).save(newer)
            let db = dir.appendingPathComponent(databaseName)
            try Data(contentsOf: other.appendingPathComponent(databaseName)).write(to: db, options: .atomic)
            if futureFormat { try execute("PRAGMA user_version=9", in: db) }
            let before = try databaseFiles(dir)
            XCTAssertThrowsError(try late.save(recovered)) { error in
                if futureFormat {
                    guard case ConversationStoreError.unsupportedSchemaVersion = error else { return XCTFail("\(error)") }
                } else {
                    guard case ConversationStoreError.storedGenerationChanged = error else { return XCTFail("\(error)") }
                }
            }
            XCTAssertEqual(try databaseFiles(dir), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("conversations_records.rejected.sqlite").path))
        }
    }

    func testRecoveryDefersForBusyDatabasesAndCanRetry() throws {
        for lockBackup in [false, true] {
            let dir = try folder()
            let (seed, _) = try damagedStore(in: dir, unreadableHeader: false)
            let store = try ConversationStore(directoryURL: dir)
            guard case .recoveredFromBackup(let recovered, _) = try store.load() else { return XCTFail("Expected fallback") }
            let db = (lockBackup ? dir.appendingPathComponent("previous-records") : dir).appendingPathComponent(databaseName)
            var h: OpaquePointer?
            XCTAssertEqual(sqlite3_open_v2(db.path, &h, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
            defer { sqlite3_close(h) }
            XCTAssertEqual(sqlite3_exec(h, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
            let before = try databaseFiles(dir)
            XCTAssertThrowsError(try store.save(recovered)) { error in
                XCTAssertEqual((error as NSError).code & 0xff, Int(SQLITE_BUSY))
            }
            XCTAssertEqual(try databaseFiles(dir), before)
            XCTAssertEqual(sqlite3_exec(h, "ROLLBACK", nil, nil, nil), SQLITE_OK)
            let interruptedSeed = dir.appendingPathComponent(".recovery-staging")
            try FileManager.default.createDirectory(at: interruptedSeed, withIntermediateDirectories: true)
            try Data("unfinished seed".utf8).write(to: interruptedSeed.appendingPathComponent(databaseName))
            try store.save(recovered)
            XCTAssertFalse(FileManager.default.fileExists(atPath: interruptedSeed.path))
            let id = seed.conversations[0].id
            XCTAssertEqual(try primary(ConversationStore(directoryURL: dir).load()).messagesByConversation[id], seed.messagesByConversation[id])
        }
    }

    private func editRow(_ row: ChatMessage) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(row)) as? [String:Any])
        object["schemaVersion"] = ConversationStore.currentSchemaVersion + 1
        object["role"] = "native-role-added-in-next-version"
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testIncompatibleFutureRowRefusesRecoveryAndSaveEvenWithAnotherBadRow() throws {
        for damageAnotherRow in [false, true] {
            let dir = try folder(), seed = fixture()
            let store = try ConversationStore(directoryURL: dir)
            try store.save(seed)
            var next = seed
            let id = next.conversations[0].id
            let last = try XCTUnwrap(next.messagesByConversation[id]?.last)
            next.messagesByConversation[id]![0].text = "second generation"
            try store.save(next)
            let db = dir.appendingPathComponent(databaseName)
            let future = try editRow(last)
            try execute("UPDATE records SET value=X'\(hex(future))',hash=X'\(hex(SHA256.hash(data: future)))' WHERE key='m:\(last.id)'", in: db)
            if damageAnotherRow {
                try execute("UPDATE records SET hash=X'00' WHERE key='layout'", in: db)
            }
            let before = try databaseFiles(dir)
            let reader = try ConversationStore(directoryURL: dir)
            for action: () throws -> Void in [{ _ = try reader.load() }, { try reader.save(seed) }] {
                XCTAssertThrowsError(try action()) { error in
                    guard case ConversationStoreError.unsupportedSchemaVersion(2) = error else { return XCTFail("\(error)") }
                }
            }
            XCTAssertEqual(try databaseFiles(dir), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("conversations_records.rejected.sqlite").path))
        }
    }

    func testNativeLegacyJSONDetectsNestedNewerModelBeforeRecovery() throws {
        let seed = fixture(), encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(seed)) as? [String:Any])
        let cid = seed.conversations[0].id
        let future = try JSONSerialization.jsonObject(with: editRow(seed.messagesByConversation[cid]![0]))
        // An undecodable sibling precedes the incompatible native message.
        root["messagesByConversation"] = [cid.uuidString, ["unreadable sibling", future]] as [Any]
        let bytes = try JSONSerialization.data(withJSONObject: root)
        XCTAssertThrowsError(try ConversationStore.decodeValidatedSnapshot(from: bytes)) { error in
            guard case ConversationStoreError.unsupportedSchemaVersion(2) = error else { return XCTFail("\(error)") }
        }
        let dir = try folder(), previous = try LegacyConversationStore(directoryURL: dir)
        try previous.save(seed)
        try previous.save(seed)
        let path = dir.appendingPathComponent("conversations_v1.json")
        try bytes.write(to: path, options: .atomic)
        XCTAssertThrowsError(try LegacyConversationStore(directoryURL: dir).load()) { error in
            guard case ConversationStoreError.unsupportedSchemaVersion(2) = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    func testMissingRecordHeadDistinguishesTheMigrationMarkerFromAnActualFutureArchive() throws {
        for actualFutureArchive in [true, false] {
            let dir = try folder(), seed = fixture()
            let store = try ConversationStore(directoryURL: dir)
            try store.save(seed)
            var latest = seed
            let cid = seed.conversations[0].id
            latest.messagesByConversation[cid]![0].text = "newer"
            try store.save(latest)
            try execute("DELETE FROM generations WHERE slot=0", in: dir.appendingPathComponent(databaseName))
            let path = dir.appendingPathComponent("conversations_v1.json")
            if actualFutureArchive {
                var future = latest
                future.schemaVersion = 2
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let contents = try encoder.encode(future)
                try contents.write(to: path, options: .atomic)
                let before = try databaseFiles(dir)
                XCTAssertThrowsError(try ConversationStore(directoryURL: dir).load()) { error in
                    guard case ConversationStoreError.unsupportedSchemaVersion(2) = error else { return XCTFail("\(error)") }
                }
                XCTAssertEqual(try Data(contentsOf: path), contents)
                XCTAssertEqual(try databaseFiles(dir), before)
            } else {
                guard case .recoveredFromBackup(let prior, _) = try ConversationStore(directoryURL: dir).load() else {
                    return XCTFail("An exact migration marker must still recover its independent predecessor")
                }
                XCTAssertEqual(prior.messagesByConversation, seed.messagesByConversation)
            }
        }
    }

    func testFirstMigrationRacesKeepTheNewPrimaryAndReloadItOnRetry() throws {
        typealias Step = ConversationRecordDatabase.LegacyImportStep
        for pause in [Step.beforeRead, .beforeWrite, .beforeVerification] {
            let dir = try folder()
            let seed = fixture()
            try LegacyConversationStore(directoryURL: dir).save(seed)
            let reader = try ConversationRecordDatabase(directory: dir, fileManager: .default)
            let chat = seed.conversations[0].id
            let winner = ChatMessage(conversationID: chat, role: .user, text: "concurrent native save",
                                     createdAt: stamp, updatedAt: stamp)
            var afterWinner: [Data]?
            reader.onLegacyImportStepForTesting = { step in
                guard step == pause else { return }
                let writer = try ConversationStore(directoryURL: dir)
                var snapshot = try self.primary(writer.load())
                snapshot.messagesByConversation[chat]!.append(winner)
                try writer.save(snapshot)
                afterWinner = try self.databaseFiles(dir)
            }

            XCTAssertThrowsError(try reader.load(), "step \(pause)") { error in
                guard case ConversationStoreError.storedGenerationChanged = error else {
                    return XCTFail("step \(pause): \(error)")
                }
            }
            let committedBytes = try XCTUnwrap(afterWinner)
            XCTAssertEqual(try databaseFiles(dir), committedBytes)
            let rejected = dir.appendingPathComponent("conversations_records.rejected.sqlite")
            XCTAssertFalse(FileManager.default.fileExists(atPath: rejected.path))

            reader.onLegacyImportStepForTesting = nil
            var fresh = try primary(reader.load())
            XCTAssertEqual(fresh.messagesByConversation[chat], seed.messagesByConversation[chat]! + [winner])
            let later = ChatMessage(conversationID: chat, role: .user, text: "after explicit reload",
                                    createdAt: stamp, updatedAt: stamp)
            fresh.messagesByConversation[chat]!.append(later)
            try reader.save(fresh, authorizedReduction: false)
            XCTAssertEqual(try primary(ConversationStore(directoryURL: dir).load()).messagesByConversation[chat],
                           seed.messagesByConversation[chat]! + [winner, later])
            XCTAssertFalse(FileManager.default.fileExists(atPath: rejected.path))
        }
    }

    func testAnOlderInitializationRacingAnotherWriterDoesNotPromoteTheBackup() throws {
        let dir = try folder(), seed = fixture(), db = dir.appendingPathComponent(databaseName)
        try ConversationStore(directoryURL: dir).save(seed)
        // A real 4978-generation header has no lineage, but a valid hash.
        var handle: OpaquePointer?, stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_prepare_v2(handle, "SELECT payload FROM generations WHERE slot=0", -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        let bytes = Data(bytes: try XCTUnwrap(sqlite3_column_blob(stmt, 0)), count: Int(sqlite3_column_bytes(stmt, 0)))
        sqlite3_finalize(stmt); sqlite3_close(handle)
        var header = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String:Any])
        header.removeValue(forKey: "lineage")
        let legacy = try JSONSerialization.data(withJSONObject: header)
        try execute("UPDATE generations SET payload=X'\(hex(legacy))',hash=X'\(hex(SHA256.hash(data: legacy)))' WHERE slot=0", in: db)
        let reader = try ConversationRecordDatabase(directory: dir, fileManager: .default)
        let cid = seed.conversations[0].id
        let added = ChatMessage(conversationID: cid, role: .user, text: "other writer", createdAt: stamp, updatedAt: stamp)
        reader.beforeInitialBackupForTesting = {
            let writer = try ConversationStore(directoryURL: dir)
            var changed = try self.primary(writer.load())
            changed.messagesByConversation[cid]!.append(added)
            try writer.save(changed)
        }
        XCTAssertThrowsError(try reader.load()) { error in
            guard case ConversationStoreError.storedGenerationChanged = error else { return XCTFail("\(error)") }
        }
        reader.beforeInitialBackupForTesting = nil
        let fresh = try primary(reader.load())
        XCTAssertEqual(fresh.messagesByConversation[cid]?.last, added)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("conversations_records.rejected.sqlite").path))
    }

    func testPreviousAttachmentSurvivesEditsAndTombstonesUntilBothGenerationsReleaseIt() throws {
        for deleteRow in [false, true] {
            let dir = try folder()
            var seed = fixture()
            let folder = try AttachmentStore.directory()
            let photoURL = folder.appendingPathComponent(UUID().uuidString + ".png")
            let draftURL = folder.appendingPathComponent(UUID().uuidString + ".txt")
            let sharedURL = folder.appendingPathComponent(UUID().uuidString + ".pdf")
            let bytes = Data("native synthetic attachment".utf8)
            for f in [photoURL, draftURL, sharedURL] { try bytes.write(to: f) }
            defer { for f in [photoURL, draftURL, sharedURL] { try? FileManager.default.removeItem(at: f) } }
            let photo = MessageAttachment(kind: .image, localURL: photoURL)
            let draft = MessageAttachment(kind: .file, localURL: draftURL)
            let shared = MessageAttachment(kind: .file, localURL: sharedURL)
            let id = seed.conversations[0].id
            seed.messagesByConversation[id]![1].attachments = [photo, shared]
            seed.messagesByConversation[id]![0].attachments = [shared]
            let store = try ConversationStore(directoryURL: dir)
            try store.save(seed)
            var current = seed
            if deleteRow { current.messagesByConversation[id]!.remove(at: 1) }
            else { current.messagesByConversation[id]![1].attachments = [] }
            try store.save(current, authorizedDestructiveReduction: deleteRow)
            let reopened = try ConversationStore(directoryURL: dir)
            var live = try primary(reopened.load())
            let names = Set([photoURL, draftURL, sharedURL].map(\.lastPathComponent))
            func sweep() -> AttachmentStore.ReclaimResult {
                AttachmentStore.reclaimUnreferencedFiles(referencedBy: live.messagesByConversation, retaining: [draft]) { unused in
                    var result = AttachmentStore.ReclaimResult()
                    do {
                        try reopened.withRemovableAttachmentFiles(unused.intersection(names)) {
                            result = AttachmentStore.removeStoredFiles(named: $0)
                        }
                    } catch { XCTFail("\(error)") }
                    return result
                }
            }
            // The eager edit-removal path and the launch sweep both consult this authority.
            var safe = Set<String>()
            try reopened.withRemovableAttachmentFiles([photoURL.lastPathComponent, sharedURL.lastPathComponent]) { safe = $0 }
            XCTAssertTrue(safe.isEmpty)
            XCTAssertEqual(sweep().removedFileCount, 0)
            XCTAssertEqual(try Data(contentsOf: photoURL), bytes)
            let copy = try self.folder().appendingPathComponent("damaged")
            try FileManager.default.copyItem(at: dir, to: copy)
            try execute("UPDATE records SET hash=X'00' WHERE key='layout'", in: copy.appendingPathComponent(databaseName))
            let recovered = try ConversationStore(directoryURL: copy)
            guard case .recoveredFromBackup(let prior, _) = try recovered.load() else { return XCTFail("Expected recovery") }
            let url = try XCTUnwrap(prior.messagesByConversation[id]?[1].attachments.first?.localURL)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            try recovered.withRemovableAttachmentFiles(names) { _ in XCTFail("Recovery must not authorize cleanup") }

            live.messagesByConversation[id]![0].text += " rotate "
            try reopened.save(live)
            XCTAssertEqual(sweep().removedFileCount, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: photoURL.path))
            XCTAssertEqual(try Data(contentsOf: draftURL), bytes)
            XCTAssertEqual(try Data(contentsOf: sharedURL), bytes)
        }
    }

    func testReplicaLockOrAStaleReaderDefersOnlyCleanup() throws {
        let dir = try folder(), seed = fixture(), id = seed.conversations[0].id
        let writer = try ConversationStore(directoryURL: dir)
        try writer.save(seed)
        let stale = try ConversationStore(directoryURL: dir)
        _ = try primary(stale.load())
        let previous = dir.appendingPathComponent("previous-records/" + databaseName)
        var lock: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(previous.path, &lock, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(lock, "BEGIN EXCLUSIVE", nil, nil, nil), SQLITE_OK)
        var authorized = false
        _ = try? writer.withRemovableAttachmentFiles(["orphan.txt"]) { _ in authorized = true }
        XCTAssertFalse(authorized)
        sqlite3_exec(lock, "ROLLBACK", nil, nil, nil); sqlite3_close(lock)
        var next = seed
        next.messagesByConversation[id]![0].text += " newer"
        try writer.save(next)
        try stale.withRemovableAttachmentFiles(["orphan.txt"]) { _ in XCTFail("Stale generation must not authorize cleanup") }
        try writer.withRemovableAttachmentFiles(["orphan.txt"]) { authorized = $0.contains("orphan.txt") }
        XCTAssertTrue(authorized)
    }
}

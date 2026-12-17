import CryptoKit
import Foundation
import SQLite3
import os

struct Conversation: Codable, Identifiable, Hashable {
    static let defaultTitle = "新聊天"
    static let currentSummaryCursorDomainVersion = 1

    let id: UUID
    var title: String
    let createdAt: Date
    var updatedAt: Date
    var isPinned: Bool
    var assistantID: String?
    var groupAssistantIDs: [String]
    /// Per-member overrides belong to this conversation, not the shared assistant.
    /// Optional so existing conversation records decode without a migration.
    var groupModelSelections: [String: ModelSelection]?
    var truncateIndex: Int
    enum ContextAction: String, Codable, Hashable { case compressed, cleared }
    var contextAction: ContextAction? {
        didSet {
            if contextAction != .compressed { compressionMarkerAfterGroup = nil }
        }
    }
    /// UI only. The provider boundary stays at truncateIndex even when we
    /// retain recent turns. Older records did not store the operation position.
    var compressionMarkerAfterGroup: String?

    // Old recordings had only the boundary and summary. A new clear operation
    // must remain identifiable even if it leaves an earlier summary in place.
    var compressedContextText: String? {
        guard truncateIndex >= 0, contextAction != .cleared,
              let summary, !summary.isEmpty else { return nil }
        return summary
    }

    // Automatic window maintenance has its own cursor while a manual boundary
    // is active. Never rewrite the summary the user is inspecting or re-summarize
    // the recent verbatim tail into the next chat request.
    struct WindowSummary: Codable, Hashable {
        var text: String?
        var count: Int
    }
    var separateWindowSummary: WindowSummary?
    var rollingSummary: WindowSummary {
        get { separateWindowSummary ?? WindowSummary(text: summary, count: lastSummarizedMessageCount) }
        set {
            if truncateIndex >= 0 {
                separateWindowSummary = newValue
            } else {
                separateWindowSummary = nil
                summary = newValue.text
                lastSummarizedMessageCount = newValue.count
            }
        }
    }
    var versionSelections: [String: Int]
    var summary: String?
    var lastSummarizedMessageCount: Int
    var summaryCursorDomainVersion: Int?
    var chatSuggestions: [String]
    var providerID: String?
    var modelID: String?
    var schemaVersion: Int
    var migrationMetadata: MigrationMetadata?

    /// Missing ownership is not shared ownership. Legacy orphan chats stay
    /// stored, but must not follow the currently selected assistant.
    func belongsToSingleChatAssistant(_ id: String) -> Bool {
        groupAssistantIDs.count < 2 && assistantID == id
    }

    init(
        id: UUID = UUID(),
        title: String = Conversation.defaultTitle,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        isPinned: Bool = false,
        assistantID: String? = nil,
        groupAssistantIDs: [String] = [],
        groupModelSelections: [String: ModelSelection]? = nil,
        truncateIndex: Int = -1,
        versionSelections: [String: Int] = [:],
        summary: String? = nil,
        lastSummarizedMessageCount: Int = 0,
        summaryCursorDomainVersion: Int? =
            Conversation.currentSummaryCursorDomainVersion,
        chatSuggestions: [String] = [],
        providerID: String? = nil,
        modelID: String? = nil,
        schemaVersion: Int = ConversationStore.currentSchemaVersion,
        migrationMetadata: MigrationMetadata? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isPinned = isPinned
        self.assistantID = assistantID
        self.groupAssistantIDs = groupAssistantIDs
        self.groupModelSelections = groupModelSelections
        self.truncateIndex = truncateIndex
        self.versionSelections = versionSelections
        self.summary = summary
        self.lastSummarizedMessageCount = lastSummarizedMessageCount
        self.summaryCursorDomainVersion = summaryCursorDomainVersion
        self.chatSuggestions = chatSuggestions
        self.providerID = providerID
        self.modelID = modelID
        self.schemaVersion = schemaVersion
        self.migrationMetadata = migrationMetadata
    }
}

struct ChatMessage: Codable, Identifiable, Hashable {
    enum Role: String, Codable, Hashable {
        case user
        case assistant
        case system
        case tool
    }

    enum Status: String, Codable, Hashable {
        case complete
        case streaming
        case cancelled
        case interrupted
        case failed
    }

    let id: UUID
    let conversationID: UUID
    let role: Role
    var text: String
    let createdAt: Date
    /// Offset at send time, retained across timezone/DST changes and backups.
    /// Older messages have no recorded local offset; do not invent one for them.
    var sentTimeZoneOffsetSeconds: Int?
    var updatedAt: Date
    var status: Status
    var replySegmentation: ReplySegmentation?
    /// One durable user turn can contain several independently editable bubbles.
    var userSendBatchID: UUID?
    /// Kept in the transcript across restarts, but excluded from provider history.
    var isPendingUserSend: Bool?
    /// The error shown when this reply failed, retained for later inspection.
    /// Older messages and interruptions without a reported error have no reason.
    var interruptionReason: String?
    /// Orders received generation content independently of presentation frames
    /// and wall-clock timestamps. Absent on messages saved by older versions.
    var streamingRevision: UInt64?
    var parts: [MessagePart]
    var reasoningSegments: [ReasoningSegment]
    var attachments: [MessageAttachment]
    /// When true, the user has collapsed this message's image group and those
    /// images are excluded from later historical-image uploads. `nil` keeps
    /// existing persisted messages backward compatible and means expanded.
    var historicalImagesCollapsed: Bool?
    var toolEvents: [ToolEvent]
    /// Optional since older backups contain only client tool events.
    var nativeSearch: NativeSearchSummary?
    var tokenUsage: TokenUsage?
    var modelID: String?
    var providerID: String?
    var groupID: String?
    var versionGroupID: String?
    var version: Int
    // Read only when importing question-linked history from builds 5341–5343.
    var userEditParentID: UUID?
    var isUserEditVersion: Bool?
    var reactions: MessageReactions
    var schemaVersion: Int
    var migrationMetadata: MigrationMetadata?

    func continuesUserBatch(after previous: ChatMessage?) -> Bool {
        role == .user && userSendBatchID != nil
            && previous?.role == .user && previous?.userSendBatchID == userSendBatchID
    }

    var isStreaming: Bool {
        get { status == .streaming }
        set { status = newValue ? .streaming : .complete }
    }

    /// `groupID` is the author assistant identifier in the native app. Keep the
    /// message-version grouping key separate so group-chat authors never collapse
    /// into one logical message.
    var versionGroupKey: String {
        versionGroupID ?? id.uuidString
    }

    mutating func interruptUnfinishedGeneration() {
        status = .interrupted
        nativeSearch?.interruptIfRunning()
        for index in reasoningSegments.indices where reasoningSegments[index].finishedAt == nil {
            reasoningSegments[index].finishedAt = max(updatedAt, reasoningSegments[index].startedAt ?? updatedAt)
        }
        for index in toolEvents.indices
        where toolEvents[index].status == .pending || toolEvents[index].status == .running {
            toolEvents[index].status = .failed
            ToolHistoryContext.recordInterruption(&toolEvents[index])
        }
    }

    init(
        id: UUID = UUID(),
        conversationID: UUID,
        role: Role,
        text: String,
        createdAt: Date = .now,
        sentTimeZoneOffsetSeconds: Int? = nil,
        updatedAt: Date = .now,
        status: Status = .complete,
        replySegmentation: ReplySegmentation? = nil,
        userSendBatchID: UUID? = nil,
        isPendingUserSend: Bool? = nil,
        interruptionReason: String? = nil,
        parts: [MessagePart]? = nil,
        reasoningSegments: [ReasoningSegment] = [],
        attachments: [MessageAttachment] = [],
        historicalImagesCollapsed: Bool? = nil,
        toolEvents: [ToolEvent] = [],
        nativeSearch: NativeSearchSummary? = nil,
        tokenUsage: TokenUsage? = nil,
        modelID: String? = nil,
        providerID: String? = nil,
        groupID: String? = nil,
        versionGroupID: String? = nil,
        version: Int = 0,
        isUserEditVersion: Bool? = nil,
        reactions: MessageReactions = MessageReactions(),
        schemaVersion: Int = ConversationStore.currentSchemaVersion,
        migrationMetadata: MigrationMetadata? = nil
    ) {
        self.id = id
        self.conversationID = conversationID
        self.role = role
        self.text = text
        self.createdAt = createdAt
        self.sentTimeZoneOffsetSeconds = sentTimeZoneOffsetSeconds
        self.updatedAt = updatedAt
        self.status = status
        self.replySegmentation = replySegmentation
        self.userSendBatchID = userSendBatchID
        self.isPendingUserSend = isPendingUserSend
        self.interruptionReason = interruptionReason
        self.parts = parts ?? [MessagePart(kind: .text, text: text)]
        self.reasoningSegments = reasoningSegments
        self.attachments = attachments
        self.historicalImagesCollapsed = historicalImagesCollapsed
        self.toolEvents = toolEvents
        self.nativeSearch = nativeSearch
        if status != .streaming { self.nativeSearch?.interruptIfRunning() }
        self.tokenUsage = tokenUsage
        self.modelID = modelID
        self.providerID = providerID
        self.groupID = groupID ?? id.uuidString
        self.versionGroupID = versionGroupID
        self.version = version
        self.isUserEditVersion = isUserEditVersion
        self.reactions = reactions
        self.schemaVersion = schemaVersion
        self.migrationMetadata = migrationMetadata
    }
}

struct MessagePart: Codable, Hashable {
    enum Kind: String, Codable, Hashable {
        case text
        case reasoning
        case attachment
        case toolCall
        case toolResult
        case usage
    }

    var id: UUID
    var kind: Kind
    var text: String?
    var attachmentID: UUID?
    var toolEventID: UUID?
    var metadata: [String: String]

    init(
        id: UUID = UUID(),
        kind: Kind,
        text: String? = nil,
        attachmentID: UUID? = nil,
        toolEventID: UUID? = nil,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.attachmentID = attachmentID
        self.toolEventID = toolEventID
        self.metadata = metadata
    }
}

struct ReasoningSegment: Codable, Identifiable, Hashable {
    let id: UUID
    var text: String
    var startedAt: Date?
    var finishedAt: Date?
    var expanded: Bool
    var metadata: [String: String]

    init(
        id: UUID = UUID(),
        text: String,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        expanded: Bool = false,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.text = text
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.expanded = expanded
        self.metadata = metadata
    }
}

struct MessageAttachment: Codable, Identifiable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case image
        case file
        case audio
        case video
        case location
    }

    let id: UUID
    var kind: Kind
    var localURL: URL?
    var remoteURL: URL?
    var fileName: String?
    var mimeType: String?
    var byteCount: Int64?
    var metadata: [String: String]

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case localURL
        case remoteURL
        case fileName
        case mimeType
        case byteCount
        case metadata
    }

    init(
        id: UUID = UUID(),
        kind: Kind,
        localURL: URL? = nil,
        remoteURL: URL? = nil,
        fileName: String? = nil,
        mimeType: String? = nil,
        byteCount: Int64? = nil,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.kind = kind
        self.localURL = localURL
        self.remoteURL = remoteURL
        self.fileName = fileName
        self.mimeType = mimeType
        self.byteCount = byteCount
        self.metadata = metadata
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        kind = try container.decode(Kind.self, forKey: .kind)
        fileName = try container.decodeIfPresent(String.self, forKey: .fileName)
        mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        byteCount = try container.decodeIfPresent(Int64.self, forKey: .byteCount)
        metadata = try container.decodeIfPresent([String: String].self, forKey: .metadata) ?? [:]
        remoteURL = try container.decodeIfPresent(URL.self, forKey: .remoteURL)
        let persistedLocalReference = try container.decodeIfPresent(String.self, forKey: .localURL)
        localURL = AttachmentStore.resolvePersistedLocalURL(persistedLocalReference)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(
            AttachmentStore.persistedLocalReference(for: localURL),
            forKey: .localURL
        )
        try container.encodeIfPresent(remoteURL, forKey: .remoteURL)
        try container.encodeIfPresent(fileName, forKey: .fileName)
        try container.encodeIfPresent(mimeType, forKey: .mimeType)
        try container.encodeIfPresent(byteCount, forKey: .byteCount)
        try container.encode(metadata, forKey: .metadata)
    }
}

struct ToolEvent: Codable, Identifiable, Hashable {
    enum Status: String, Codable, Hashable {
        case pending
        case running
        case complete
        case failed
    }

    let id: UUID
    var providerEventID: String?
    var name: String
    var argumentsJSON: String?
    var resultText: String?
    var status: Status
    var createdAt: Date
    var updatedAt: Date
    var metadata: [String: String]

    init(
        id: UUID = UUID(),
        providerEventID: String? = nil,
        name: String,
        argumentsJSON: String? = nil,
        resultText: String? = nil,
        status: Status = .pending,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.providerEventID = providerEventID
        self.name = name
        self.argumentsJSON = argumentsJSON
        self.resultText = resultText
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.metadata = metadata
    }
}

struct TokenUsage: Codable, Hashable {
    var promptTokens: Int?
    var completionTokens: Int?
    var cachedTokens: Int?
    var cacheWriteTokens: Int?
    var cacheWrite30mTokens: Int?
    var cacheWrite12hTokens: Int?
    var totalTokens: Int?
    var durationMilliseconds: Int?
}

struct MessageReactions: Codable, Hashable {
    var assistantReaction: String?
    var userReaction: String?
    var assistantReactionAuthorID: String?
    var bookmarkedAt: Date?
}

struct MigrationMetadata: Codable, Hashable {
    var source: String?
    var sourceID: String?
    var sourceSchemaVersion: Int?
    var importedAt: Date?
    var notes: [String: String]

    init(
        source: String? = nil,
        sourceID: String? = nil,
        sourceSchemaVersion: Int? = nil,
        importedAt: Date? = nil,
        notes: [String: String] = [:]
    ) {
        self.source = source
        self.sourceID = sourceID
        self.sourceSchemaVersion = sourceSchemaVersion
        self.importedAt = importedAt
        self.notes = notes
    }
}

struct ConversationSnapshot: Codable, Hashable {
    var schemaVersion: Int
    var createdAt: Date
    var updatedAt: Date
    var conversations: [Conversation]
    var messagesByConversation: [UUID: [ChatMessage]]
    var destructiveReductionAuthorized: Bool?

    init(
        schemaVersion: Int = ConversationStore.currentSchemaVersion,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        conversations: [Conversation] = [],
        messagesByConversation: [UUID: [ChatMessage]] = [:],
        destructiveReductionAuthorized: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.conversations = conversations
        self.messagesByConversation = messagesByConversation
        self.destructiveReductionAuthorized = destructiveReductionAuthorized
    }
}

// Builds 5341–5343 stored the immediate answer to each wording in its own
// group. Only those immediate answers are alternatives to the same question.
// A later, independently written follow-up keeps its own group and identity.
extension ConversationSnapshot {
    var messageIDSet: Set<UUID> {
        Set(messagesByConversation.values.joined().lazy.map(\.id))
    }

    @discardableResult
    mutating func detachLegacyUserReplies() -> Bool {
        var changed = false
        for index in conversations.indices {
            let id = conversations[index].id
            guard var rows = messagesByConversation[id],
                  rows.contains(where: { $0.userEditParentID != nil }) else { continue }
            Self.detachLegacyUserReplies(in: &rows, conversation: &conversations[index])
            messagesByConversation[id] = rows
            changed = true
        }
        return changed
    }

    private struct ReplyPosition: Hashable {
        let question: String
        let author: String?
        let occurrence: Int
    }

    private static func detachLegacyUserReplies(in rows: inout [ChatMessage], conversation: inout Conversation) {
        let selections = conversation.versionSelections
        let groups = Dictionary(grouping: rows.indices, by: { rows[$0].versionGroupKey })
        let ordered = groups.values.sorted { $0[0] < $1[0] }
        func precedes(_ i: Int, _ j: Int) -> Bool {
            if rows[i].version != rows[j].version { return rows[i].version < rows[j].version }
            if rows[i].createdAt != rows[j].createdAt { return rows[i].createdAt < rows[j].createdAt }
            return rows[i].id.uuidString < rows[j].id.uuidString
        }
        func selected(_ group: [Int]) -> Int {
            let indices = group.sorted(by: precedes)
            let value = selections[rows[group[0]].versionGroupKey]
            return indices.first(where: { rows[$0].version == value }) ?? indices[indices.count - 1]
        }
        let questionRows = rows.indices.filter { rows[$0].isUserEditVersion == true }
        let questions = Dictionary(questionRows.map { (rows[$0].id, rows[$0].versionGroupKey) },
                                   uniquingKeysWith: { first, _ in first })
        var visibleOwners = Set<UUID>()
        var countByOwner: [UUID: [String?: Int]] = [:]
        var ended = Set<UUID>()
        var alternatives: [ReplyPosition: [[Int]]] = [:]
        var formerlyHiddenGroups = Set<String>()
        for group in ordered {
            let row = rows[selected(group)]
            let parentVisible = row.userEditParentID.map { visibleOwners.contains($0) } ?? true
            if row.isUserEditVersion == true, parentVisible { visibleOwners.insert(row.id) }
            if !parentVisible { formerlyHiddenGroups.insert(row.versionGroupKey) }
            guard let owner = row.userEditParentID, let question = questions[owner] else { continue }
            guard row.role == .assistant else { ended.insert(owner); continue }
            guard !ended.contains(owner) else { continue }
            let author = conversation.groupAssistantIDs.count >= 2 ? row.groupID : nil
            let occurrence = countByOwner[owner]?[author] ?? 0
            countByOwner[owner, default: [:]][author] = occurrence + 1
            let position = ReplyPosition(question: question, author: author, occurrence: occurrence)
            alternatives[position, default: []].append(group)
        }

        for siblings in alternatives.values where siblings.count > 1 {
            // The original answer normally predates the edited answer even when
            // its raw record follows a later historical insertion.
            let byCreation = siblings.sorted {
                let left = $0.map { rows[$0].createdAt }.min()!
                let right = $1.map { rows[$0].createdAt }.min()!
                return left == right ? $0[0] < $1[0] : left < right
            }
            let canonical = rows[byCreation[0][0]].versionGroupKey
            let active = byCreation.first { group in
                rows[group[0]].userEditParentID.map { visibleOwners.contains($0) } == true
            }
            let selectedIndex = selected(active ?? byCreation[0])
            let indices = byCreation.flatMap { $0.sorted(by: precedes) }
            for group in byCreation {
                let oldKey = rows[group[0]].versionGroupKey
                conversation.versionSelections.removeValue(forKey: oldKey)
                if active != nil { formerlyHiddenGroups.remove(oldKey) }
            }
            for (version, index) in indices.enumerated() {
                rows[index].versionGroupID = canonical
                rows[index].version = version
            }
            conversation.versionSelections[canonical] = rows[selectedIndex].version
        }
        for index in rows.indices where rows[index].userEditParentID != nil { rows[index].userEditParentID = nil }
        if !formerlyHiddenGroups.isEmpty {
            // The new linear transcript can include additional old follow-ups.
            // A summary of the previously visible path cannot cover them.
            if conversation.summary?.isEmpty == false { conversation.truncateIndex = -1 }
            conversation.summary = nil
            conversation.contextAction = nil
            conversation.separateWindowSummary = nil
            conversation.lastSummarizedMessageCount = 0
            conversation.chatSuggestions = []
        }
    }
}

struct PendingGenerationCompletionRecord: Codable, Hashable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var runID: UUID
    var conversationID: UUID
    var createdAt: Date
    var completedAt: Date?
    var message: ChatMessage?
    var sequence: UInt64?

    init(
        runID: UUID,
        conversationID: UUID,
        createdAt: Date = .now,
        completedAt: Date? = nil,
        message: ChatMessage? = nil,
        sequence: UInt64? = nil
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.runID = runID
        self.conversationID = conversationID
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.message = message
        self.sequence = sequence
    }
}

/// Merges only a newer payload for an existing, unfinished reply. Deletion,
/// cancellation and user-owned message metadata remain authoritative.
enum StreamingMessageRecovery {
    @discardableResult
    static func merge(
        _ incoming: ChatMessage, into snapshot: inout ConversationSnapshot,
        previouslyJournaled: ChatMessage? = nil
    ) -> Bool {
        guard let revision = incoming.streamingRevision, revision > 0,
              incoming.role == .assistant,
              let conversationIndex = snapshot.conversations.firstIndex(where: { $0.id == incoming.conversationID }),
              var messages = snapshot.messagesByConversation[incoming.conversationID],
              let index = messages.firstIndex(where: { $0.id == incoming.id }) else { return false }
        var current = messages[index]
        guard current.role == .assistant,
              current.conversationID == incoming.conversationID,
              current.groupID == incoming.groupID,
              current.versionGroupID == incoming.versionGroupID,
              current.version == incoming.version,
              current.providerID == incoming.providerID,
              current.modelID == incoming.modelID else { return false }
        let newerUnfinished = (current.status == .streaming || current.status == .interrupted)
            && revision > (current.streamingRevision ?? 0)
        // Image post-processing can extend an already completed text reply.
        // Permit that only with an exact verified predecessor, so an edited,
        // cancelled or otherwise changed terminal row is never overwritten.
        let verifiedFinalExtension = current.status == .complete && incoming.status == .complete
            && current == previouslyJournaled && incoming != current
            && revision >= (current.streamingRevision ?? 0)
        guard newerUnfinished || verifiedFinalExtension else { return false }
        current.text = incoming.text
        current.parts = incoming.parts
        current.reasoningSegments = incoming.reasoningSegments
        current.attachments = incoming.attachments
        current.toolEvents = incoming.toolEvents
        current.nativeSearch = incoming.nativeSearch
        current.tokenUsage = incoming.tokenUsage
        current.interruptionReason = incoming.interruptionReason
        current.streamingRevision = revision
        current.updatedAt = max(current.updatedAt, incoming.updatedAt)
        if incoming.status == .streaming {
            current.interruptUnfinishedGeneration()
        } else {
            current.status = incoming.status
        }
        messages[index] = current
        snapshot.messagesByConversation[incoming.conversationID] = messages
        snapshot.conversations[conversationIndex].updatedAt = max(
            snapshot.conversations[conversationIndex].updatedAt, current.updatedAt
        )
        return true
    }
}

/// One global, bounded stream-save lane. Token delivery only marks identities;
/// the owner captures the latest payload when the lane is ready to write.
@MainActor
final class StreamingCheckpointScheduler {
    private let interval: Duration
    private let clock = ContinuousClock()
    private let write: @MainActor (Set<UUID>) async -> Void
    private let didFinishBatch: @MainActor () -> Void
    private var dirty = Set<UUID>()
    private var scheduled: Task<Void, Never>?
    private var writing: Task<Void, Never>?
    private var nextWriteAt: ContinuousClock.Instant?
    private var urgent = false

    init(interval: Duration = .seconds(2),
         didFinishBatch: @escaping @MainActor () -> Void = {},
         write: @escaping @MainActor (Set<UUID>) async -> Void) {
        self.interval = interval
        self.didFinishBatch = didFinishBatch
        self.write = write
    }

    var hasWork: Bool { !dirty.isEmpty || writing != nil }

    func markDirty(_ id: UUID) {
        dirty.insert(id)
        schedule()
    }

    func flush() {
        urgent = true
        scheduled?.cancel()
        scheduled = nil
        schedule()
    }

    func remove(_ id: UUID) {
        dirty.remove(id)
        if dirty.isEmpty {
            urgent = false
            scheduled?.cancel()
            scheduled = nil
            if writing == nil { didFinishBatch() }
        }
    }

    func cancelPending() {
        dirty.removeAll()
        urgent = false
        scheduled?.cancel()
        scheduled = nil
        if writing == nil { didFinishBatch() }
    }

    private func schedule() {
        guard writing == nil, !dirty.isEmpty, scheduled == nil else { return }
        let deadline = urgent ? clock.now : (nextWriteAt ?? clock.now)
        scheduled = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) }
            catch { return }
            guard !Task.isCancelled, let self else { return }
            self.scheduled = nil
            self.beginWrite()
        }
    }

    private func beginWrite() {
        guard writing == nil, !dirty.isEmpty else { return }
        let ids = dirty
        dirty.removeAll()
        urgent = false
        nextWriteAt = clock.now.advanced(by: interval)
        writing = Task { [weak self] in
            guard let self else { return }
            await self.write(ids)
            self.writing = nil
            // A background flush lease covers its requested batch, including
            // an urgent follow-up captured while a previous write was busy.
            // Ordinary future tokens must not hold that lease through the
            // next throttle interval or turn it into generation keep-alive.
            if !self.urgent || self.dirty.isEmpty { self.didFinishBatch() }
            if self.dirty.isEmpty {
                self.urgent = false
            }
            else { self.schedule() }
        }
    }
}

enum PendingGenerationCompletionJournal {
    static let directoryName = "PendingGenerationCompletions"
    static let maximumRecordByteCount = 16 * 1_024 * 1_024
    // Recovery can run on foreground/unlock while completion awaits a write.
    // Readers, writers and removal share a lane so recovery never consumes a
    // truncated/in-flight journal or unlinks one underneath its writer.
    private static let queue = DispatchQueue(
        label: "com.uuzsama450.mocca.completion-journal", qos: .utility
    )

    struct RecoveryReport {
        var recoveredMessageIDs: [UUID] = []
        var filesReadyForRemoval: [URL] = []
        var failures: [String] = []

        var requiresConversationSave: Bool {
            !recoveredMessageIDs.isEmpty
        }
    }

    // All mutable file/encoder state is confined to the shared journal lane.
    // Immutable ChatMessage value snapshots may be submitted from MainActor.
    final class Writer: @unchecked Sendable {
        let runID: UUID
        let conversationID: UUID
        private let fileURLs: [URL]
        private let fileManager: FileManager
        private var handles: [FileHandle] = []
        private let encoder = PendingGenerationCompletionJournal.makeEncoder()
        private let queue = PendingGenerationCompletionJournal.queue
        private var lastMessage: ChatMessage?
        private var lastSlot = 0
        private var sequence: UInt64 = 0
        private var closed = false

        // Test/diagnostic callers receive the last verified slot, never the
        // replacement currently being written.
        var fileURL: URL { queue.sync { fileURLs[lastSlot] } }
        var containsRecoveryMessage: Bool { queue.sync { lastMessage != nil } }

        private final class WriteRequest: @unchecked Sendable {
            let message: ChatMessage
            init(_ message: ChatMessage) { self.message = message }
        }

        fileprivate init(runID: UUID, conversationID: UUID,
                         directory: URL, fileManager: FileManager) {
            self.runID = runID
            self.conversationID = conversationID
            self.fileManager = fileManager
            fileURLs = [
                directory.appendingPathComponent("\(runID.uuidString.lowercased()).json"),
                directory.appendingPathComponent("\(runID.uuidString.lowercased()).previous.json")
            ]
        }

        deinit { for handle in handles { try? handle.close() } }

        fileprivate func prepareOnQueue() throws {
            guard !closed else { throw ConversationStoreError.persistenceBlocked }
            guard handles.isEmpty else { return }
            try fileManager.createDirectory(at: fileURLs[0].deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
            do {
                for url in fileURLs {
                    var attributes: [FileAttributeKey: Any] = [:]
                    #if os(iOS)
                    attributes[.protectionKey] = FileProtectionType.completeUnlessOpen
                    #endif
                    guard fileManager.createFile(atPath: url.path, contents: Data(), attributes: attributes) else {
                        throw ConversationStoreError.persistenceBlocked
                    }
                    handles.append(try FileHandle(forUpdating: url))
                }
                try writeRecord(PendingGenerationCompletionRecord(runID: runID, conversationID: conversationID),
                                slot: 0, synchronize: false)
            } catch {
                for handle in handles { try? handle.close() }
                handles.removeAll()
                for url in fileURLs { try? fileManager.removeItem(at: url) }
                throw error
            }
        }

        func persistCompletedMessage(_ message: ChatMessage) throws {
            try queue.sync { try persistOnQueue(message, checkpoint: false) }
        }

        func persistCheckpoint(_ message: ChatMessage) throws {
            try queue.sync { try persistOnQueue(message, checkpoint: true) }
        }

        func enqueueCompletedMessage(
            _ message: ChatMessage,
            completion: @escaping @Sendable (Result<Void, Error>) -> Void
        ) {
            enqueue(message, checkpoint: false, completion: completion)
        }

        func enqueueCheckpoint(
            _ message: ChatMessage,
            completion: @escaping @Sendable (Result<Void, Error>) -> Void
        ) {
            enqueue(message, checkpoint: true, completion: completion)
        }

        private func enqueue(_ message: ChatMessage, checkpoint: Bool,
                             completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
            let request = WriteRequest(message)
            queue.async { [self, request] in
                completion(Result { try persistOnQueue(request.message, checkpoint: checkpoint) })
            }
        }

        private func persistOnQueue(_ message: ChatMessage, checkpoint: Bool) throws {
            guard !closed, message.id == runID, message.conversationID == conversationID,
                  message.role == .assistant,
                  checkpoint ? (message.status == .streaming && (message.streamingRevision ?? 0) > 0)
                             : message.status != .streaming else {
                throw ConversationStoreError.invalidSnapshotStructure("待提交回复身份或状态无效")
            }
            if checkpoint, let lastMessage {
                // A final write closes admission for every old streaming
                // callback, including a checkpoint captured before an await.
                guard lastMessage.status == .streaming,
                      (message.streamingRevision ?? 0) > (lastMessage.streamingRevision ?? 0) else {
                    return
                }
            }
            guard lastMessage != message else { return }
            try prepareOnQueue()
            let nextSlot = 1 - lastSlot
            let nextSequence = sequence + 1
            try writeRecord(
                PendingGenerationCompletionRecord(
                    runID: runID, conversationID: conversationID,
                    completedAt: message.status == .streaming ? nil : .now,
                    message: message, sequence: nextSequence
                ),
                slot: nextSlot
            )
            // Replacement never truncates the last verified record. A crash
            // or failed write leaves at least that older checkpoint readable.
            lastSlot = nextSlot
            sequence = nextSequence
            lastMessage = message
        }

        func closeKeepingFile() { queue.sync { closeOnQueue() } }

        func closeAndRemoveFile() {
            queue.sync {
                closeOnQueue()
                for url in fileURLs { try? fileManager.removeItem(at: url) }
            }
        }

        private func closeOnQueue() {
            closed = true
            for handle in handles { try? handle.close() }
            handles.removeAll()
            lastMessage = nil
        }

        private func writeRecord(_ record: PendingGenerationCompletionRecord,
                                 slot: Int, synchronize: Bool = true) throws {
            let data = try encoder.encode(record)
            guard data.count <= PendingGenerationCompletionJournal.maximumRecordByteCount else {
                throw ConversationStoreError.invalidSnapshotStructure("待提交回复超过安全大小上限")
            }
            let handle = handles[slot]
            try handle.seek(toOffset: 0)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: data)
            if synchronize { try handle.synchronize() }
            try handle.seek(toOffset: 0)
            guard try handle.read(upToCount: data.count + 1) == data else {
                throw ConversationStoreError.stagedWriteMismatch
            }
        }
    }

    static func makeWriter(
        runID: UUID, conversationID: UUID,
        fileManager: FileManager = .default, directoryURL: URL? = nil
    ) throws -> Writer {
        let writer = try unpreparedWriter(runID: runID, conversationID: conversationID,
                                          fileManager: fileManager, directoryURL: directoryURL)
        try queue.sync { try writer.prepareOnQueue() }
        return writer
    }

    /// Preparation enters the same lane before subsequent saves, but never
    /// makes a send animation wait for file creation or a manifest sync.
    static func makeDeferredWriter(
        runID: UUID, conversationID: UUID,
        fileManager: FileManager = .default, directoryURL: URL? = nil
    ) throws -> Writer {
        let writer = try unpreparedWriter(runID: runID, conversationID: conversationID,
                                          fileManager: fileManager, directoryURL: directoryURL)
        queue.async {
            do { try writer.prepareOnQueue() }
            catch { NSLog("[generation-journal] preparation failed: %@", error.localizedDescription) }
        }
        return writer
    }

    private static func unpreparedWriter(
        runID: UUID, conversationID: UUID, fileManager: FileManager, directoryURL: URL?
    ) throws -> Writer {
        Writer(runID: runID, conversationID: conversationID,
               directory: try resolvedDirectory(fileManager: fileManager, directoryURL: directoryURL),
               fileManager: fileManager)
    }

    static func mergeRecoverableCompletions(
        into snapshot: inout ConversationSnapshot,
        fileManager: FileManager = .default,
        directoryURL: URL? = nil
    ) -> RecoveryReport {
        queue.sync {
            mergeRecoverableCompletionsOnQueue(into: &snapshot,
                                               fileManager: fileManager, directoryURL: directoryURL)
        }
    }

    private static func mergeRecoverableCompletionsOnQueue(
        into snapshot: inout ConversationSnapshot,
        fileManager: FileManager,
        directoryURL: URL?
    ) -> RecoveryReport {
        var report = RecoveryReport()
        let directory: URL
        do {
            directory = try resolvedDirectory(
                fileManager: fileManager,
                directoryURL: directoryURL
            )
        } catch {
            report.failures.append(error.localizedDescription)
            return report
        }
        guard fileManager.fileExists(atPath: directory.path) else {
            return report
        }

        let files: [URL]
        do {
            files = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
            )
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch {
            report.failures.append(error.localizedDescription)
            return report
        }

        let decoder = makeDecoder()
        var newest: [UUID: PendingGenerationCompletionRecord] = [:]
        var predecessors: [UUID: PendingGenerationCompletionRecord] = [:]
        var manifests: [UUID: URL] = [:]
        for fileURL in files {
            do {
                let byteCount = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard byteCount > 0, byteCount <= maximumRecordByteCount else { continue }
                let record = try decoder.decode(PendingGenerationCompletionRecord.self,
                                                from: Data(contentsOf: fileURL))
                guard record.schemaVersion <= PendingGenerationCompletionRecord.currentSchemaVersion else {
                    report.failures.append("\(fileURL.lastPathComponent)：待提交回复结构无效")
                    continue
                }
                guard let message = record.message else {
                    manifests[record.runID] = fileURL
                    continue
                }
                guard record.runID == message.id, record.conversationID == message.conversationID,
                      message.role == .assistant,
                      message.status != .streaming || (message.streamingRevision ?? 0) > 0 else {
                    report.failures.append("\(fileURL.lastPathComponent)：待提交回复身份或状态无效")
                    continue
                }
                if let previous = newest[record.runID] {
                    if (previous.sequence ?? 0) > (record.sequence ?? 0) {
                        if (record.sequence ?? 0) > (predecessors[record.runID]?.sequence ?? 0) {
                            predecessors[record.runID] = record
                        }
                        continue
                    }
                    predecessors[record.runID] = previous
                }
                newest[record.runID] = record
            } catch {
                report.failures.append("\(fileURL.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        for (runID, record) in newest {
            guard let message = record.message,
                  let conversationIndex = snapshot.conversations.firstIndex(where: { $0.id == record.conversationID }) else {
                report.failures.append("\(runID)：待提交回复的会话不存在")
                continue
            }
            // Include a torn companion slot in retirement only after its
            // surviving record has been safely reconciled with the store.
            let ownedFiles = files.filter {
                $0.lastPathComponent.lowercased().hasPrefix(runID.uuidString.lowercased() + ".")
            }
            if message.streamingRevision != nil {
                if StreamingMessageRecovery.merge(
                    message, into: &snapshot, previouslyJournaled: predecessors[runID]?.message
                ) {
                    report.recoveredMessageIDs.append(message.id)
                }
                // New records require an existing unfinished owner. A deleted,
                // newer or terminal row must never be resurrected/rolled back.
                report.filesReadyForRemoval.append(contentsOf: ownedFiles)
                continue
            }

            // Compatibility for completions written before progress revisions
            // existed (their empty placeholder may have been removed on load).
            var messages = snapshot.messagesByConversation[record.conversationID] ?? []
            if let index = messages.firstIndex(where: { $0.id == message.id }) {
                let current = messages[index]
                if current == message {
                    report.filesReadyForRemoval.append(contentsOf: ownedFiles)
                    continue
                }
                guard current.role == .assistant,
                      current.status == .streaming || current.status == .interrupted
                        || current.status == .cancelled
                        || current.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    report.failures.append("\(runID)：已有不同的完整消息，未覆盖")
                    continue
                }
                messages[index] = message
            } else {
                let insertionIndex = messages.firstIndex { $0.createdAt > message.createdAt } ?? messages.endIndex
                messages.insert(message, at: insertionIndex)
            }
            snapshot.messagesByConversation[record.conversationID] = messages
            snapshot.conversations[conversationIndex].updatedAt = max(
                snapshot.conversations[conversationIndex].updatedAt, message.updatedAt
            )
            report.recoveredMessageIDs.append(message.id)
            report.filesReadyForRemoval.append(contentsOf: ownedFiles)
        }
        // An abandoned run with only a manifest has no recoverable payload.
        for (runID, url) in manifests where newest[runID] == nil {
            report.filesReadyForRemoval.append(url)
            // Only retire an empty companion. An invalid nonempty record may
            // need later diagnosis/recovery and must not be treated as a seed.
            let emptyCompanions = files.filter {
                $0.lastPathComponent.lowercased().hasPrefix(runID.uuidString.lowercased() + ".")
                    && (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 0
            }
            report.filesReadyForRemoval.append(contentsOf: emptyCompanions)
        }
        return report
    }

    static func removeFiles(
        _ fileURLs: [URL],
        fileManager: FileManager = .default
    ) {
        queue.sync {
            for fileURL in Set(fileURLs) {
                try? fileManager.removeItem(at: fileURL)
            }
        }
    }

    private static func resolvedDirectory(
        fileManager: FileManager,
        directoryURL: URL?
    ) throws -> URL {
        if let directoryURL {
            return directoryURL
        }
        guard let root = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw ConversationStoreError.missingApplicationSupport
        }
        return root.appendingPathComponent(directoryName, isDirectory: true)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

enum ConversationStoreError: LocalizedError {
    case missingApplicationSupport
    case missingAfterFailedLoad
    case storedGenerationChanged
    case unsupportedSchemaVersion(Int)
    case persistenceBlocked
    case stagedWriteMismatch
    case invalidSnapshotStructure(String)

    var errorDescription: String? {
        switch self {
        case .missingApplicationSupport: ErrorLocalization.lookup("无法打开本地聊天记录目录")
        case .missingAfterFailedLoad: ErrorLocalization.lookup("先前读取失败后找不到聊天记录文件，已停止创建空存档")
        case .storedGenerationChanged: ErrorLocalization.lookup("聊天存档已被另一实例更新，请重新载入")
        case let .unsupportedSchemaVersion(version):
            ErrorLocalization.format("聊天记录来自更高版本（schema %@），已停止用当前版本覆盖", [String(describing: version)])
        case .persistenceBlocked:
            ErrorLocalization.lookup("聊天记录未能安全写入，恢复操作没有完成")
        case .stagedWriteMismatch:
            ErrorLocalization.lookup("聊天记录临时文件校验失败，已停止替换原存档")
        case let .invalidSnapshotStructure(reason):
            ErrorLocalization.format("聊天记录结构无效（%@），已停止覆盖原存档", [String(describing: reason)])
        }
    }
}

enum ConversationPersistencePolicy {
    static func permitsConversationCountChange(
        from committedCount: Int,
        to candidateCount: Int,
        allowDestructiveReduction: Bool
    ) -> Bool {
        allowDestructiveReduction
            || committedCount == 0
            || candidateCount >= committedCount
    }

    static func permitsMessageCountChange(
        from committedCount: Int,
        to candidateCount: Int,
        allowDestructiveReduction: Bool
    ) -> Bool {
        allowDestructiveReduction
            || committedCount == 0
            || candidateCount >= committedCount
    }

    static func permitsRetainedIDs<ID: Hashable>(
        from committedIDs: Set<ID>,
        to candidateIDs: Set<ID>,
        allowDestructiveReduction: Bool
    ) -> Bool {
        allowDestructiveReduction
            || committedIDs.isSubset(of: candidateIDs)
    }
}

/// Reuses only byte encodings, never persisted state. Access stays on the store's
/// existing serial save executor, just like its JSONEncoder/JSONDecoder.
/// The schema remains v1: UUID-keyed dictionaries encode as alternating arrays.
final class ConversationSnapshotEncoder {
    private struct Header: Encodable {
        let schemaVersion: Int
        let createdAt: Date
        let updatedAt: Date
        let conversations: [Conversation]
        let destructiveReductionAuthorized: Bool?
    }

    private struct Entry {
        let message: ChatMessage
        let data: Data
    }

    private let encoder: JSONEncoder
    private let maximumCachedBytes: Int
    private let maximumCachedMessages: Int
    private var cache: [UUID: Entry] = [:]
    private(set) var cachedByteCount = 0
    var cachedMessageCount: Int { cache.count }

    init(maximumCachedBytes: Int = 64 * 1024 * 1024,
         maximumCachedMessages: Int = 16_384) {
        self.maximumCachedBytes = max(0, maximumCachedBytes)
        self.maximumCachedMessages = max(0, maximumCachedMessages)
        encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
    }

    func encode(_ snapshot: ConversationSnapshot) throws -> Data {
        let retainedIDs = Set(snapshot.messagesByConversation.values.joined().lazy.map(\.id))
        for id in cache.keys where !retainedIDs.contains(id) {
            if let removed = cache.removeValue(forKey: id) {
                cachedByteCount -= removed.data.count
            }
        }

        var data = try encoder.encode(Header(
            schemaVersion: snapshot.schemaVersion,
            createdAt: snapshot.createdAt,
            updatedAt: snapshot.updatedAt,
            conversations: snapshot.conversations,
            destructiveReductionAuthorized: snapshot.destructiveReductionAuthorized
        ))
        // Header is a synthesized JSON object. All keys, values and message
        // strings below are still escaped/encoded by Foundation's JSONEncoder.
        data.removeLast()
        data.append(contentsOf: #","messagesByConversation":["#.utf8)
        var firstConversation = true
        for (conversationID, messages) in snapshot.messagesByConversation {
            if !firstConversation { data.append(44) }
            firstConversation = false
            data.append(try encoder.encode(conversationID))
            data.append(contentsOf: ",[".utf8)
            for (index, message) in messages.enumerated() {
                if index > 0 { data.append(44) }
                if let entry = cache[message.id], entry.message == message {
                    data.append(entry.data)
                    continue
                }
                if let removed = cache.removeValue(forKey: message.id) {
                    cachedByteCount -= removed.data.count
                }
                let encoded = try encoder.encode(message)
                data.append(encoded)
                if cache.count < maximumCachedMessages,
                   encoded.count <= maximumCachedBytes - cachedByteCount {
                    cache[message.id] = Entry(message: message, data: encoded)
                    cachedByteCount += encoded.count
                }
            }
            data.append(93)
        }
        data.append(contentsOf: "]}".utf8)
        return data
    }
}

struct LegacyConversationStore {
    static let currentSchemaVersion = 1

    fileprivate struct SchemaVersionEnvelope: Decodable {
        let schemaVersion: Int
    }

    /// A legacy JSON file may have a known outer version and a newer nested
    /// message. Inspect just version numbers if decoding the actual model fails.
    private struct LegacySchemaHints: Decodable {
        private enum Keys: String, CodingKey { case schemaVersion, conversations, messagesByConversation }
        private struct Rows: Decodable {
            var highest = 0
            init(from decoder: Decoder) throws {
                guard var rows = try? decoder.unkeyedContainer() else { return }
                while !rows.isAtEnd {
                    let row = try rows.superDecoder()
                    if let header = try? SchemaVersionEnvelope(from: row) {
                        highest = max(highest, header.schemaVersion)
                    }
                }
            }
        }
        let highest: Int
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            var version = max((try? fields.decode(Int.self, forKey: .schemaVersion)) ?? 0,
                              (try? fields.decode(Rows.self, forKey: .conversations).highest) ?? 0)
            if let groups = try? fields.superDecoder(forKey: .messagesByConversation),
               var pairs = try? groups.unkeyedContainer() {
                // Codable encodes the UUID-keyed dictionary as alternating keys and values.
                while !pairs.isAtEnd {
                    _ = try pairs.superDecoder()
                    guard !pairs.isAtEnd else { break }
                    version = max(version, try Rows(from: pairs.superDecoder()).highest)
                }
            } else if let groups = try? fields.decode([String: Rows].self, forKey: .messagesByConversation) {
                version = max(version, groups.values.lazy.map(\.highest).max() ?? 0)
            }
            highest = version
        }
    }

    private struct ReceiptSchemaEnvelope: Decodable {
        var schemaVersion: Int
    }

    private struct LegacyTrustedGenerationReceipt: Codable {
        var schemaVersion: Int
        var retainedConversationIDs: [UUID]
        var retainedMessageIDs: [UUID]
    }

    private struct TrustedGenerationReceipt: Codable {
        static let currentSchemaVersion = 2

        var schemaVersion: Int
        var snapshotSchemaVersion: Int
        var primaryDataSHA256: String
        var conversationCount: Int
        var messageCount: Int
        var conversationIDsSHA256: String
        var messageIDsSHA256: String
    }

    private enum DecodedTrustedGenerationReceipt {
        case legacy(LegacyTrustedGenerationReceipt)
        case digest(TrustedGenerationReceipt)
    }

    private struct TrustedGenerationReceiptMatch {
        var committedReceipts: [DecodedTrustedGenerationReceipt]
        var exactPrimaryDataReceipts: [
            DecodedTrustedGenerationReceipt
        ]
    }

    enum LoadResult {
        case missing
        case loaded(ConversationSnapshot)
        case recoveredFromBackup(
            ConversationSnapshot,
            primaryFailureDescription: String
        )
    }

    private let fileManager: FileManager
    private let fileURL: URL
    private let backupURL: URL
    private let trustedReceiptURL: URL
    private let stagingURL: URL
    private let receiptStagingURL: URL
    private let receiptPreparingURL: URL
    private let receiptAlternatePreparingURL: URL
    private let rejectedFirstURL: URL
    private let rejectedLatestURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let snapshotEncoder = ConversationSnapshotEncoder()

    init(
        fileManager: FileManager = .default,
        directoryURL: URL? = nil
    ) throws {
        let directory: URL
        if let directoryURL {
            directory = directoryURL
        } else {
            guard let root = fileManager.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first else {
                throw ConversationStoreError.missingApplicationSupport
            }
            directory = root.appendingPathComponent("ConversationStore", isDirectory: true)
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        self.fileManager = fileManager
        fileURL = directory.appendingPathComponent("conversations_v1.json")
        backupURL = directory.appendingPathComponent("conversations_v1.previous.json")
        trustedReceiptURL = directory.appendingPathComponent(
            "conversations_v1.trusted-generation.json"
        )
        stagingURL = directory.appendingPathComponent(
            "conversations_v1.next"
        )
        receiptStagingURL = directory.appendingPathComponent(
            "conversations_v1.trusted-generation.next.json"
        )
        receiptPreparingURL = directory.appendingPathComponent(
            "conversations_v1.trusted-generation.preparing.json"
        )
        receiptAlternatePreparingURL = directory.appendingPathComponent(
            "conversations_v1.trusted-generation.preparing-alternate.json"
        )
        rejectedFirstURL = directory.appendingPathComponent(
            "conversations_v1.rejected-first.json"
        )
        rejectedLatestURL = directory.appendingPathComponent(
            "conversations_v1.rejected-latest.json"
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    func load() throws -> LoadResult {
        let primaryData: Data
        do {
            primaryData = try Data(contentsOf: fileURL)
        } catch {
            guard Self.isFileNotFound(error) else {
                // A protection/permission/I/O failure is temporary or unknown.
                // Do not substitute an older backup and grant write access.
                throw error
            }
            return try loadBackup(
                primaryFailureDescription: "主存档缺失",
                primaryValidationError: nil
            )
        }

        do {
            let primaryDataSHA256 = Self.sha256Hex(primaryData)
            let receiptMatch = decodedTrustedGenerationReceipt(
                primaryDataSHA256: primaryDataSHA256
            )
            var snapshot = try validatedPrimarySnapshot(
                from: primaryData,
                receiptMatch: receiptMatch
            )
            let exactReceiptAuthorizesPrimary =
                receiptMatch.exactPrimaryDataReceipts.contains {
                    Self.trustedGenerationReceipt(
                        $0,
                        authorizes: snapshot
                    )
                }
            let receiptAuthorizesPrimary =
                exactReceiptAuthorizesPrimary
                || (
                    !receiptMatch.committedReceipts.isEmpty
                    && receiptMatch.committedReceipts.allSatisfy {
                        Self.trustedGenerationReceipt(
                            $0,
                            authorizes: snapshot
                        )
                    }
                )
            _ = normalizeAfterColdStart(&snapshot)
            if exactReceiptAuthorizesPrimary {
                return .loaded(snapshot)
            }
            if var previousSnapshot = try validatedBackupForComparison() {
                _ = normalizeAfterColdStart(&previousSnapshot)
                if Self.isReduced(snapshot, comparedWith: previousSnapshot) {
                    if receiptAuthorizesPrimary {
                        return .loaded(snapshot)
                    }
                    return .recoveredFromBackup(
                        previousSnapshot,
                        primaryFailureDescription: """
                        主存档比上一版异常减少（\(snapshot.conversations.count) 段 / \
                        \(Self.messageCount(in: snapshot)) 条）
                        """
                    )
                }
            }
            return .loaded(snapshot)
        } catch let error as ConversationStoreError {
            if case .unsupportedSchemaVersion = error {
                // An older app must never replace a readable newer-format
                // primary with an older backup.
                throw error
            }
            return try loadBackup(
                primaryFailureDescription: error.localizedDescription,
                primaryValidationError: error
            )
        } catch {
            // The primary bytes were readable but structurally invalid. A
            // validated previous generation is safe to display and can be
            // promoted without rotating the invalid primary over it.
            return try loadBackup(
                primaryFailureDescription: error.localizedDescription,
                primaryValidationError: error
            )
        }
    }

    func save(
        _ snapshot: ConversationSnapshot,
        preserveExistingBackup: Bool = false,
        authorizedDestructiveReduction: Bool = false
    ) throws {
        var snapshot = snapshot
        snapshot.schemaVersion = Self.currentSchemaVersion
        snapshot.updatedAt = .now
        snapshot.destructiveReductionAuthorized =
            authorizedDestructiveReduction ? true : nil
        try Self.validateSnapshotStructure(snapshot)
        let data = try snapshotEncoder.encode(snapshot)
        let dataSHA256 = Self.sha256Hex(data)
        let receiptData = try trustedGenerationReceiptData(
            for: snapshot,
            primaryDataSHA256: dataSHA256
        )
        let selectedReceiptPreparingURL =
            try receiptPreparingURLForNewSave()

        var primaryCommitted = false
        defer {
            try? fileManager.removeItem(at: stagingURL)
            if !primaryCommitted {
                try? fileManager.removeItem(
                    at: selectedReceiptPreparingURL
                )
            }
        }

        try receiptData.write(
            to: selectedReceiptPreparingURL,
            options: [.completeFileProtectionUnlessOpen]
        )
        let stagedReceiptData = try Data(
            contentsOf: selectedReceiptPreparingURL,
            options: [.mappedIfSafe]
        )
        guard stagedReceiptData == receiptData else {
            throw ConversationStoreError.stagedWriteMismatch
        }

        try data.write(
            to: stagingURL,
            options: [.completeFileProtectionUnlessOpen]
        )
        let stagedData = try Data(
            contentsOf: stagingURL,
            options: [.mappedIfSafe]
        )
        guard stagedData.count == data.count,
              Self.sha256Hex(stagedData) == dataSHA256 else {
            throw ConversationStoreError.stagedWriteMismatch
        }

        if fileManager.fileExists(atPath: fileURL.path) {
            if preserveExistingBackup {
                try preserveRejectedPrimary()
                _ = try fileManager.replaceItemAt(
                    fileURL,
                    withItemAt: stagingURL
                )
            } else {
                _ = try fileManager.replaceItemAt(
                    fileURL,
                    withItemAt: stagingURL,
                    backupItemName: backupURL.lastPathComponent,
                    options: [.withoutDeletingBackupItem]
                )
            }
        } else {
            try fileManager.moveItem(at: stagingURL, to: fileURL)
        }
        primaryCommitted = true

        // From here on the primary is committed, so failure must not be
        // reported as a failed save: callers could otherwise retry and append
        // the same user message twice. The old pending receipt was not touched
        // before commit; the selected preparing slot now exactly identifies
        // the new primary until a fixed pending/canonical slot is verified.
        var pendingReceiptInstalled = false
        do {
            try receiptData.write(
                to: receiptStagingURL,
                options: [.completeFileProtectionUnlessOpen]
            )
            let installedPendingReceiptData = try Data(
                contentsOf: receiptStagingURL,
                options: [.mappedIfSafe]
            )
            pendingReceiptInstalled =
                installedPendingReceiptData == receiptData
        } catch {
            // The preparing receipt remains an exact-hash fallback.
        }

        var canonicalReceiptInstalled = false
        do {
            try receiptData.write(
                to: trustedReceiptURL,
                options: [.completeFileProtectionUnlessOpen]
            )
            let installedReceiptData = try Data(
                contentsOf: trustedReceiptURL,
                options: [.mappedIfSafe]
            )
            canonicalReceiptInstalled = installedReceiptData == receiptData
        } catch {
            // Keep a verified pending/preparing receipt. `load()` accepts a
            // fast path only after both the full primary hash and identity
            // digests match the decoded primary.
        }
        if canonicalReceiptInstalled {
            try? fileManager.removeItem(at: receiptStagingURL)
            for url in receiptPreparingURLs {
                try? fileManager.removeItem(at: url)
            }
        } else if pendingReceiptInstalled {
            for url in receiptPreparingURLs {
                try? fileManager.removeItem(at: url)
            }
        } else {
            // The selected slot is the only exact proof needed for the newly
            // committed primary. Remove an obsolete sibling when possible;
            // if cleanup itself fails, the two fixed names still bound growth.
            for url in receiptPreparingURLs
                where url != selectedReceiptPreparingURL {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    static func decodeValidatedSnapshot(
        from data: Data
    ) throws -> ConversationSnapshot {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try validatedSnapshot(from: data, decoder: decoder)
    }

    private func validatedSnapshot(from data: Data) throws -> ConversationSnapshot {
        try Self.validatedSnapshot(from: data, decoder: decoder)
    }

    private func validatedPrimarySnapshot(
        from data: Data,
        receiptMatch: TrustedGenerationReceiptMatch
    ) throws -> ConversationSnapshot {
        let trustedSchemaVersions = Set<Int>(
            receiptMatch.exactPrimaryDataReceipts.compactMap {
                guard case let .digest(receipt) = $0,
                      receipt.snapshotSchemaVersion
                        <= Self.currentSchemaVersion else {
                    return nil
                }
                return receipt.snapshotSchemaVersion
            }
        )
        if !trustedSchemaVersions.isEmpty {
            let snapshot = try Self.decodeAndValidateModel(from: data, decoder: decoder)
            if trustedSchemaVersions.contains(snapshot.schemaVersion) {
                return snapshot
            }
        }
        return try validatedSnapshot(from: data)
    }

    private static func validatedSnapshot(
        from data: Data,
        decoder: JSONDecoder
    ) throws -> ConversationSnapshot {
        if let envelope = try? decoder.decode(SchemaVersionEnvelope.self, from: data),
           envelope.schemaVersion > currentSchemaVersion {
            throw ConversationStoreError.unsupportedSchemaVersion(envelope.schemaVersion)
        }
        return try decodeAndValidateModel(from: data, decoder: decoder)
    }

    private static func decodeAndValidateModel(from data: Data, decoder: JSONDecoder) throws -> ConversationSnapshot {
        do {
            let snapshot = try decoder.decode(ConversationSnapshot.self, from: data)
            try validateSnapshotStructure(snapshot)
            return snapshot
        } catch {
            if case ConversationStoreError.unsupportedSchemaVersion = error { throw error }
            if let hints = try? decoder.decode(LegacySchemaHints.self, from: data), hints.highest > currentSchemaVersion {
                throw ConversationStoreError.unsupportedSchemaVersion(hints.highest)
            }
            throw error
        }
    }

    @discardableResult
    fileprivate static func validateSnapshotStructure(
        _ snapshot: ConversationSnapshot
    ) throws -> (conversationIDs: Set<UUID>, messageIDs: Set<UUID>) {
        let conversationIDs = snapshot.conversations.map(\.id)
        let uniqueConversationIDs = Set(conversationIDs)
        guard uniqueConversationIDs.count == conversationIDs.count else {
            throw ConversationStoreError.invalidSnapshotStructure(
                "存在重复会话 ID"
            )
        }

        let messageConversationIDs = Set(
            snapshot.messagesByConversation.keys
        )
        guard messageConversationIDs.isSubset(
            of: uniqueConversationIDs
        ) else {
            throw ConversationStoreError.invalidSnapshotStructure(
                "存在不属于任何会话的消息分组"
            )
        }

        var uniqueMessageIDs = Set<UUID>()
        for (conversationID, messages) in
            snapshot.messagesByConversation {
            for message in messages {
                guard message.conversationID == conversationID else {
                    throw ConversationStoreError.invalidSnapshotStructure(
                        "消息所属会话与分组不一致"
                    )
                }
                guard uniqueMessageIDs.insert(message.id).inserted else {
                    throw ConversationStoreError.invalidSnapshotStructure(
                        "存在重复消息 ID"
                    )
                }
            }
        }
        let highestNestedSchemaVersion = max(
            snapshot.conversations.map(\.schemaVersion).max() ?? 0,
            snapshot.messagesByConversation.values
                .joined().lazy
                .map(\.schemaVersion)
                .max() ?? 0
        )
        let highestSchemaVersion = max(
            snapshot.schemaVersion,
            highestNestedSchemaVersion
        )
        guard highestSchemaVersion <= Self.currentSchemaVersion else {
            throw ConversationStoreError.unsupportedSchemaVersion(
                highestSchemaVersion
            )
        }
        return (uniqueConversationIDs, uniqueMessageIDs)
    }

    private func validatedBackupForComparison() throws -> ConversationSnapshot? {
        let data: Data
        do {
            data = try Data(contentsOf: backupURL)
        } catch {
            if Self.isFileNotFound(error) {
                return nil
            }
            throw error
        }

        do {
            return try validatedSnapshot(from: data)
        } catch let error as ConversationStoreError {
            if case .unsupportedSchemaVersion = error {
                throw error
            }
            return nil
        } catch {
            return nil
        }
    }

    private static func isReduced(
        _ candidate: ConversationSnapshot,
        comparedWith previous: ConversationSnapshot
    ) -> Bool {
        let candidateConversationIDs = Set(candidate.conversations.map(\.id))
        let previousConversationIDs = Set(previous.conversations.map(\.id))
        let candidateMessageIDs = messageIDs(in: candidate)
        let previousMessageIDs = messageIDs(in: previous)
        return candidate.conversations.count < previous.conversations.count
            || messageCount(in: candidate) < messageCount(in: previous)
            || !previousConversationIDs.isSubset(of: candidateConversationIDs)
            || !previousMessageIDs.isSubset(of: candidateMessageIDs)
    }

    private static func messageCount(in snapshot: ConversationSnapshot) -> Int {
        snapshot.messagesByConversation.values.reduce(0) {
            $0 + $1.count
        }
    }

    private static func messageIDs(
        in snapshot: ConversationSnapshot
    ) -> Set<UUID> {
        snapshot.messageIDSet
    }

    private func decodedTrustedGenerationReceipt(
        primaryDataSHA256: String
    ) -> TrustedGenerationReceiptMatch {
        let preparingReceipts = receiptPreparingURLs.compactMap {
            decodeTrustedGenerationReceipt(at: $0)
        }
        let committedReceipts = [
            receiptStagingURL,
            trustedReceiptURL
        ].compactMap {
            decodeTrustedGenerationReceipt(at: $0)
        }
        let exactCandidates = preparingReceipts + committedReceipts
        return TrustedGenerationReceiptMatch(
            committedReceipts: committedReceipts,
            exactPrimaryDataReceipts: exactCandidates.filter {
                guard case let .digest(receipt) = $0 else {
                    return false
                }
                return receipt.primaryDataSHA256 == primaryDataSHA256
            }
        )
    }

    private var receiptPreparingURLs: [URL] {
        [
            receiptPreparingURL,
            receiptAlternatePreparingURL
        ]
    }

    private func receiptPreparingURLForNewSave() throws -> URL {
        // A pre-commit failure must never overwrite the only exact receipt for
        // the currently committed primary. In the common steady state neither
        // fixed preparing slot exists, so this adds no primary reread/hash.
        if let unusedURL = receiptPreparingURLs.first(where: {
            !fileManager.fileExists(atPath: $0.path)
        }) {
            return unusedURL
        }

        // Both slots can coexist only around a crash or failed cleanup. Keep a
        // slot whose full hash and identity match the current primary and reuse
        // a sibling.
        let currentPrimaryData: Data
        do {
            currentPrimaryData = try Data(
                contentsOf: fileURL,
                options: [.mappedIfSafe]
            )
        } catch {
            guard Self.isFileNotFound(error) else {
                throw error
            }
            // Repeated first-save crashes can fill both fixed preparing slots
            // while no committed primary exists. There is no receipt to
            // preserve in that state, so either slot is safe to reuse.
            return receiptPreparingURL
        }
        let currentPrimaryDataSHA256 = Self.sha256Hex(currentPrimaryData)
        let currentSnapshot = try validatedSnapshot(from: currentPrimaryData)
        let exactCurrentURLs = receiptPreparingURLs.filter { url in
            guard case let .digest(receipt)? =
                    decodeTrustedGenerationReceipt(at: url) else {
                return false
            }
            return receipt.primaryDataSHA256 == currentPrimaryDataSHA256
                && Self.trustedGenerationReceipt(
                    .digest(receipt),
                    authorizes: currentSnapshot
                )
        }
        if let reusableURL = receiptPreparingURLs.first(where: {
            !exactCurrentURLs.contains($0)
        }) {
            return reusableURL
        }

        // If both fixed slots prove the same current primary, replacing either
        // one still leaves an exact receipt untouched until commit.
        return receiptPreparingURL
    }

    private func decodeTrustedGenerationReceipt(
        at url: URL
    ) -> DecodedTrustedGenerationReceipt? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return nil
        }

        let envelope: ReceiptSchemaEnvelope
        do {
            envelope = try decoder.decode(
                ReceiptSchemaEnvelope.self,
                from: data
            )
        } catch {
            return nil
        }
        guard envelope.schemaVersion
                <= TrustedGenerationReceipt.currentSchemaVersion else {
            // Receipts are derived metadata. Unknown or unreadable metadata is
            // untrusted, but it must not make an otherwise valid primary fail.
            return nil
        }

        do {
            switch envelope.schemaVersion {
            case 1:
                return .legacy(
                    try decoder.decode(
                        LegacyTrustedGenerationReceipt.self,
                        from: data
                    )
                )
            case TrustedGenerationReceipt.currentSchemaVersion:
                return .digest(
                    try decoder.decode(
                        TrustedGenerationReceipt.self,
                        from: data
                    )
                )
            default:
                return nil
            }
        } catch {
            return nil
        }
    }

    private static func trustedGenerationReceipt(
        _ receipt: DecodedTrustedGenerationReceipt?,
        authorizes snapshot: ConversationSnapshot
    ) -> Bool {
        switch receipt {
        case let .legacy(legacyReceipt):
            return Set(legacyReceipt.retainedConversationIDs)
                    == Set(snapshot.conversations.map(\.id))
                && Set(legacyReceipt.retainedMessageIDs)
                    == messageIDs(in: snapshot)
        case let .digest(digestReceipt):
            let messageIDs = snapshot.messagesByConversation.values
                .joined()
                .map(\.id)
            return digestReceipt.snapshotSchemaVersion
                    == snapshot.schemaVersion
                && digestReceipt.conversationCount
                    == snapshot.conversations.count
                && digestReceipt.messageCount == messageIDs.count
                && digestReceipt.conversationIDsSHA256
                    == stableUUIDSetDigest(
                        snapshot.conversations.map(\.id),
                        domain: "conversation-ids-v1"
                    )
                && digestReceipt.messageIDsSHA256
                    == stableUUIDSetDigest(
                        messageIDs,
                        domain: "message-ids-v1"
                    )
        case nil:
            return false
        }
    }

    private func trustedGenerationReceiptData(
        for snapshot: ConversationSnapshot,
        primaryDataSHA256: String
    ) throws -> Data {
        let messageIDs = snapshot.messagesByConversation.values
            .joined()
            .map(\.id)
        let receipt = TrustedGenerationReceipt(
            schemaVersion: TrustedGenerationReceipt.currentSchemaVersion,
            snapshotSchemaVersion: snapshot.schemaVersion,
            primaryDataSHA256: primaryDataSHA256,
            conversationCount: snapshot.conversations.count,
            messageCount: messageIDs.count,
            conversationIDsSHA256: Self.stableUUIDSetDigest(
                snapshot.conversations.map(\.id),
                domain: "conversation-ids-v1"
            ),
            messageIDsSHA256: Self.stableUUIDSetDigest(
                messageIDs,
                domain: "message-ids-v1"
            )
        )
        return try encoder.encode(receipt)
    }

    private static func stableUUIDSetDigest(
        _ ids: [UUID],
        domain: String
    ) -> String {
        var hasher = SHA256()
        let separator = Data([0])
        hasher.update(data: Data(domain.utf8))
        hasher.update(data: separator)
        for value in Set(ids)
            .map(\.uuidString)
            .sorted() {
            hasher.update(data: Data(value.utf8))
            hasher.update(data: separator)
        }
        return hexString(hasher.finalize())
    }

    private static func sha256Hex(_ data: Data) -> String {
        hexString(SHA256.hash(data: data))
    }

    private static func hexString<Bytes: Sequence>(
        _ bytes: Bytes
    ) -> String where Bytes.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func preserveRejectedPrimary() throws {
        let rejectedData = try Data(contentsOf: fileURL)
        let destination = fileManager.fileExists(
            atPath: rejectedFirstURL.path
        ) ? rejectedLatestURL : rejectedFirstURL
        try rejectedData.write(
            to: destination,
            options: [.completeFileProtectionUnlessOpen]
        )
        let preservedData = try Data(
            contentsOf: destination,
            options: [.mappedIfSafe]
        )
        guard preservedData == rejectedData else {
            throw ConversationStoreError.stagedWriteMismatch
        }
    }

    private func loadBackup(
        primaryFailureDescription: String,
        primaryValidationError: Error?
    ) throws -> LoadResult {
        do {
            let backupData = try Data(contentsOf: backupURL)
            var snapshot = try validatedSnapshot(from: backupData)
            _ = normalizeAfterColdStart(&snapshot)
            return .recoveredFromBackup(
                snapshot,
                primaryFailureDescription: primaryFailureDescription
            )
        } catch {
            if Self.isFileNotFound(error) {
                if let primaryValidationError {
                    throw primaryValidationError
                }
                return .missing
            }
            throw error
        }
    }

    fileprivate static func isFileNotFound(_ error: Error) -> Bool {
        let cocoaError = error as NSError
        return cocoaError.domain == NSCocoaErrorDomain
            && cocoaError.code == CocoaError.fileReadNoSuchFile.rawValue
    }

    fileprivate func normalizeAfterColdStart(_ snapshot: inout ConversationSnapshot) -> Bool {
        var changed = snapshot.detachLegacyUserReplies()
        for conversation in snapshot.conversations {
            // Most histories contain no unfinished reply. Avoid mutating their
            // arrays merely to discover that there is nothing to normalize:
            // keeping value storage shared also avoids a cold first-save diff.
            if let existing = snapshot.messagesByConversation[conversation.id],
               !existing.contains(where: { $0.status == .streaming }) {
                continue
            }
            var messages = snapshot.messagesByConversation[conversation.id] ?? []
            // Preserve empty, reasoning-only and tool-only replies as explicit
            // interruptions. Their presence is also the ownership anchor for a
            // newer journal checkpoint; removing them would lose that boundary.
            for index in messages.indices where messages[index].status == .streaming {
                messages[index].interruptUnfinishedGeneration()
                changed = true
            }
            snapshot.messagesByConversation[conversation.id] = messages
        }
        return changed
    }
}

// Shared by the application guard and the record-store diff.
struct ConversationSaveIdentity: Sendable {
    let conversationCount: Int
    let messageCount: Int
    let conversationIDs: Set<UUID>
    let messageIDs: Set<UUID>

    static func capture(_ snapshot: ConversationSnapshot) -> Self {
        Self(
            conversationCount: snapshot.conversations.count,
            messageCount: snapshot.messagesByConversation.values.reduce(0) { $0 + $1.count },
            conversationIDs: Set(snapshot.conversations.map(\.id)),
            messageIDs: Set(snapshot.messagesByConversation.values.joined().lazy.map(\.id))
        )
    }
}


/// One instance belongs to ConversationStoreSaveExecutor's serial queue.
/// The legacy JSON reader remains the import/export and schema authority.
struct ConversationStore {
    static let currentSchemaVersion = LegacyConversationStore.currentSchemaVersion
    typealias LoadResult = LegacyConversationStore.LoadResult
    private let records: ConversationRecordDatabase

    init(fileManager: FileManager = .default, directoryURL: URL? = nil) throws {
        guard let directory = directoryURL ?? fileManager.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first?.appendingPathComponent("ConversationStore", isDirectory: true) else {
            throw ConversationStoreError.missingApplicationSupport
        }
        records = try ConversationRecordDatabase(directory: directory, fileManager: fileManager)
    }

    func load() throws -> LoadResult { try records.load() }
    func withRemovableAttachmentFiles(_ names: Set<String>, perform: (Set<String>) -> Void) throws {
        try records.withRemovableAttachmentFiles(names, perform: perform)
    }
    @discardableResult
    func save(_ snapshot: ConversationSnapshot, preserveExistingBackup: Bool = false,
              authorizedDestructiveReduction: Bool = false,
              validatingIdentity: ((ConversationSaveIdentity) throws -> Void)? = nil) throws -> ConversationSaveIdentity {
        try records.save(snapshot, authorizedReduction: authorizedDestructiveReduction,
                         validatingIdentity: validatingIdentity)
    }
    static func decodeValidatedSnapshot(from data: Data) throws -> ConversationSnapshot {
        try LegacyConversationStore.decodeValidatedSnapshot(from: data)
    }
}

/// A committed generation contains small generation metadata and independently
/// encoded values. An independent database retains the preceding snapshot,
/// also through record updates rather than full-file copies.
final class ConversationRecordDatabase {
    private struct Layout: Codable, Equatable {
        var schemaVersion: Int
        var conversations: [UUID]
        var messages: [UUID: [UUID]]
        init(_ snapshot: ConversationSnapshot) {
            schemaVersion = snapshot.schemaVersion
            conversations = snapshot.conversations.map(\.id)
            messages = snapshot.messagesByConversation.mapValues { $0.map(\.id) }
        }
    }
    private struct SnapshotIndex {
        let layout: Layout
        let conversationIDs: Set<UUID>
        let messageIDs: Set<UUID>

        static func prepare(
            _ snapshot: ConversationSnapshot,
            reusing previous: Self? = nil,
            committed: ConversationSnapshot? = nil
        ) -> Self {
            guard let previous, let committed else {
                return capture(snapshot)
            }

            var layout = previous.layout
            layout.schemaVersion = snapshot.schemaVersion
            layout.conversations = snapshot.conversations.map(\.id)
            layout.messages = [:]
            layout.messages.reserveCapacity(snapshot.messagesByConversation.count)
            var removed: [[UUID]] = []
            var added: [[UUID]] = []

            for (conversationID, messages) in snapshot.messagesByConversation {
                let priorMessages = committed.messagesByConversation[conversationID] ?? []
                let priorIDs = previous.layout.messages[conversationID] ?? []
                // These are immutable value arrays, retained by the committed
                // snapshot. Equal live buffers prove every row is unchanged;
                // no address escapes this comparison or survives a save.
                if messages.count == priorMessages.count,
                   messages.withUnsafeBufferPointer({ current in
                       priorMessages.withUnsafeBufferPointer { prior in
                           current.baseAddress == prior.baseAddress
                       }
                   }) {
                    layout.messages[conversationID] = priorIDs
                    continue
                }

                let ids = messages.map(\.id)
                layout.messages[conversationID] = ids
                // Content edits and streaming retain the global identity set.
                // An append only adds its suffix. Structural edits take the
                // general path; all removals precede additions so moving a row
                // between conversations cannot hide it or a duplicate.
                if ids == priorIDs { continue }
                if ids.starts(with: priorIDs) {
                    added.append(Array(ids.dropFirst(priorIDs.count)))
                } else {
                    removed.append(priorIDs)
                    added.append(ids)
                }
            }
            for (conversationID, ids) in previous.layout.messages
                where snapshot.messagesByConversation[conversationID] == nil {
                removed.append(ids)
            }
            var messageIDs = previous.messageIDs
            for ids in removed { messageIDs.subtract(ids) }
            for ids in added { messageIDs.formUnion(ids) }
            // The caller still checks exact counts, ownership, schema and
            // reduction authorization before encoding or committing anything.
            return Self(layout: layout, conversationIDs: Set(layout.conversations),
                        messageIDs: messageIDs)
        }

        private static func capture(_ snapshot: ConversationSnapshot) -> Self {
            let layout = Layout(snapshot)
            return Self(layout: layout, conversationIDs: Set(layout.conversations),
                        messageIDs: Set(layout.messages.values.joined()))
        }

        var identity: ConversationSaveIdentity {
            ConversationSaveIdentity(
                conversationCount: layout.conversations.count,
                messageCount: layout.messages.values.reduce(0) { $0 + $1.count },
                conversationIDs: conversationIDs, messageIDs: messageIDs
            )
        }
    }

    private struct Generation: Codable {
        var id: Int64
        var createdAt: Date
        var updatedAt: Date
        var destructiveReductionAuthorized: Bool?
        // Optional for reading 4978. A restored/recreated primary gets a new
        // lineage, so equal generation numbers cannot identify unrelated data.
        var lineage: UUID?
    }
    private let directory: URL
    private let isReplica: Bool
    private var replica: ConversationRecordDatabase?
    private var replacementRequired = false
    private var missingHead = false
    private var lineage = UUID()
    private let fileManager: FileManager
    private let legacy: LegacyConversationStore
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var connection: OpaquePointer?
    private var committed: ConversationSnapshot?
    // Only the current authoritative generation; no per-save history grows.
    private var committedIndex: SnapshotIndex?
    private var generation: Int64 = 0
    private var didLoad = false
    private(set) var lastChangedRecordCount = 0
    private(set) var lastEncodedByteCount = 0
    #if DEBUG
    /// Fault injection is instance-local and has no production caller.
    var failBeforeCommitForTesting = false
    var beforeInitialBackupForTesting: (() throws -> Void)?
    enum LegacyImportStep { case beforeRead, beforeWrite, beforeVerification }
    var onLegacyImportStepForTesting: ((LegacyImportStep) throws -> Void)?
    private(set) var lastStageTimings: [String: Double] = [:]
    private(set) var lastReplicaStageTimings: [String: Double] = [:]
    private(set) var lastReplicaRecordCount = 0
    private(set) var decodedSnapshotCount = 0
    var replicaDecodedSnapshotCount: Int { replica?.decodedSnapshotCount ?? 0 }
    #endif

    init(directory: URL, fileManager: FileManager, isReplica: Bool = false) throws {
        self.directory = directory
        self.isReplica = isReplica
        self.fileManager = fileManager
        legacy = try LegacyConversationStore(fileManager: fileManager, directoryURL: directory)
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = Self.makeRecordDecoder()
    }
    deinit { if let connection { sqlite3_close(connection) } }
    private func failure(_ detail: String) -> Error {
        Self.recordError(detail)
    }
    private func check(_ code: Int32) throws {
        guard code == SQLITE_OK || code == SQLITE_DONE || code == SQLITE_ROW else {
            let description = connection.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开数据库"
            if code & 0xff == SQLITE_CORRUPT || code & 0xff == SQLITE_NOTADB {
                throw failure(description)
            }
            // Busy, protection, permission and I/O failures are not evidence
            // that older data should replace the primary.
            throw NSError(domain: "Mocca.RecordSQLite", code: Int(code),
                          userInfo: [NSLocalizedDescriptionKey: description])
        }
    }
    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(connection, sql, nil, nil, nil))
    }
    private func statement(_ sql: String) throws -> OpaquePointer {
        var result: OpaquePointer?
        try check(sqlite3_prepare_v2(connection, sql, -1, &result, nil))
        guard let result else { throw failure("无法准备事务") }
        return result
    }
    private func bind(_ data: Data?, to statement: OpaquePointer, at index: Int32) throws {
        guard let data else { try check(sqlite3_bind_null(statement, index)); return }
        try data.withUnsafeBytes { bytes in
            try check(sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(bytes.count),
                                        unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
        }
    }
    private func bind(_ text: String, to statement: OpaquePointer, at index: Int32) throws {
        try check(sqlite3_bind_text(statement, index, text, -1,
                                   unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
    }
    private func data(_ statement: OpaquePointer, _ column: Int32) -> Data? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: count)
    }
    private func digest(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }

    private func open() throws {
        guard connection == nil else { return }
        let url = directory.appendingPathComponent("conversations_records.sqlite")
        // Directory protection is inherited by SQLite's journal and database.
        try fileManager.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen],
                                      ofItemAtPath: directory.path)
        var db: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        connection = db
        var ready = false
        defer {
            if !ready, let connection {
                sqlite3_close(connection)
                self.connection = nil
            }
        }
        try check(code)
        // A single application-owned writer: lock contention fails promptly;
        // never add a busy-retry loop to the synchronous send path.
        sqlite3_busy_timeout(connection, 0)
        try execute("PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL; PRAGMA fullfsync=ON;")
        let version = try statement("PRAGMA user_version")
        defer { sqlite3_finalize(version) }
        try check(sqlite3_step(version))
        let schemaVersion = sqlite3_column_int(version, 0)
        guard schemaVersion <= 1 else { throw ConversationStoreError.unsupportedSchemaVersion(Int(schemaVersion) + 1000) }
        try execute("""
            CREATE TABLE IF NOT EXISTS generations(slot INTEGER PRIMARY KEY, payload BLOB NOT NULL, hash BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS records(key TEXT PRIMARY KEY, value BLOB, hash BLOB,
                prior BLOB, prior_hash BLOB, generation INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS records_generation ON records(generation);
            CREATE INDEX IF NOT EXISTS records_prior ON records(generation) WHERE prior IS NOT NULL;
            CREATE INDEX IF NOT EXISTS records_deleted ON records(generation) WHERE value IS NULL;
            """)
        // Reopening an initialized primary or backup must not dirty its header
        // merely to write the same version again. Keep schema repair above and
        // initialize an unversioned database only after that work succeeds.
        if schemaVersion != 1 {
            try execute("PRAGMA user_version=1;")
        }
        try fileManager.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen],
                                      ofItemAtPath: url.path)
        ready = true
    }

    private func readGeneration(_ slot: Int) throws -> Generation? {
        let query = try statement("SELECT payload, hash FROM generations WHERE slot=\(slot)")
        defer { sqlite3_finalize(query) }
        let result = sqlite3_step(query)
        if result == SQLITE_DONE { return nil }
        try check(result)
        guard let payload = data(query, 0), digest(payload) == data(query, 1) else {
            throw failure("提交记录校验失败")
        }
        return try decoder.decode(Generation.self, from: payload)
    }
    private func putGeneration(_ info: Generation, slot: Int) throws {
        let bytes = try encoder.encode(info)
        let query = try statement("INSERT OR REPLACE INTO generations(slot,payload,hash) VALUES(\(slot),?,?)")
        defer { sqlite3_finalize(query) }
        try bind(bytes, to: query, at: 1)
        try bind(digest(bytes), to: query, at: 2)
        try check(sqlite3_step(query))
    }
    private struct StoredRow {
        let key: String
        let value: Data
        let hash: Data

        func decode(with decoder: JSONDecoder) throws -> DecodedRow {
            guard Data(SHA256.hash(data: value)) == hash else { throw recordError("记录校验失败") }
            if key == "layout" { return .layout(try decoder.decode(Layout.self, from: value)) }
            if key.hasPrefix("c:") {
                let chat = try decoder.decode(Conversation.self, from: value)
                guard key == "c:\(chat.id)" else { throw recordError("会话身份不匹配") }
                return .conversation(chat)
            }
            guard key.hasPrefix("m:") else { throw recordError("存在未被索引的记录") }
            let message = try decoder.decode(ChatMessage.self, from: value)
            guard key == "m:\(message.id)" else { throw recordError("消息身份不匹配") }
            return .message(message)
        }
    }

    private enum DecodedRow {
        case layout(Layout)
        case conversation(Conversation)
        case message(ChatMessage)
    }

    /// Keep hash-table buckets small while the ordered message arrays are being built.
    /// Only the serial assembly step owns these boxes.
    private final class LoadedMessageBox {
        let message: ChatMessage

        init(_ message: ChatMessage) {
            self.message = message
        }
    }

    private struct LoadedRows {
        var layout: Layout?
        var conversations: [UUID: Conversation] = [:]
        var messages: [UUID: LoadedMessageBox] = [:]

        mutating func append(_ rows: [DecodedRow]) throws {
            for row in rows {
                switch row {
                case .layout(let value):
                    guard layout == nil else { throw recordError("重复会话索引") }
                    layout = value
                case .conversation(let chat):
                    guard conversations.updateValue(chat, forKey: chat.id) == nil else {
                        throw recordError("存在重复会话 ID")
                    }
                case .message(let message):
                    guard messages.updateValue(LoadedMessageBox(message), forKey: message.id) == nil else {
                        throw recordError("存在重复消息 ID")
                    }
                }
            }
        }

        mutating func snapshot(for info: Generation) throws -> (snapshot: ConversationSnapshot, index: SnapshotIndex) {
            guard let layout else { throw recordError("缺少会话索引") }
            var snapshot = ConversationSnapshot(schemaVersion: layout.schemaVersion,
                                               createdAt: info.createdAt, updatedAt: info.updatedAt,
                                               destructiveReductionAuthorized: info.destructiveReductionAuthorized)
            snapshot.conversations = try layout.conversations.map { id in
                guard let chat = conversations.removeValue(forKey: id) else { throw recordError("会话缺失") }
                return chat
            }
            for (id, orderedIDs) in layout.messages {
                snapshot.messagesByConversation[id] = try orderedIDs.map { messageID in
                    guard let box = messages.removeValue(forKey: messageID) else { throw recordError("消息缺失") }
                    return box.message
                }
            }
            guard conversations.isEmpty, messages.isEmpty else { throw recordError("存在未被索引的记录") }
            let identity = try LegacyConversationStore.validateSnapshotStructure(snapshot)
            return (snapshot, SnapshotIndex(layout: layout, conversationIDs: identity.conversationIDs,
                                            messageIDs: identity.messageIDs))
        }
    }

    private static func makeRecordDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(ConversationRecordDateDecoder.decode)
        return decoder
    }

    private static func recordError(_ detail: String) -> ConversationStoreError {
        .invalidSnapshotStructure("记录存储：\(detail)")
    }

    private func decodeBatch(_ rows: [StoredRow], into loaded: inout LoadedRows) throws {
        guard !rows.isEmpty else { return }
        // SQLite and the maps are confined to the caller. Workers see immutable bytes
        // and use independent decoders. Consume results in source order after they join.
        let lanes = min(4, ProcessInfo.processInfo.activeProcessorCount, max(1, rows.count / 48))
        guard lanes > 1 else {
            try loaded.append(rows.map { try $0.decode(with: decoder) })
            return
        }
        let results = OSAllocatedUnfairLock(initialState: [Int: Result<[DecodedRow], Error>]())
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
            let range = (rows.count * lane / lanes)..<(rows.count * (lane + 1) / lanes)
            let decoder = Self.makeRecordDecoder()
            let decoded = Result { try rows[range].map { try $0.decode(with: decoder) } }
            results.withLock { $0[lane] = decoded }
        }
        let batches = results.withLock { $0 }
        for lane in 0..<lanes {
            guard let batch = batches[lane] else { throw Self.recordError("记录读取未完成") }
            try loaded.append(batch.get())
        }
    }

    private func decodeSnapshot(_ info: Generation) throws -> (snapshot: ConversationSnapshot, index: SnapshotIndex) {
        #if DEBUG
        decodedSnapshotCount += 1
        #endif
        let query = try statement("SELECT key,value,hash,generation FROM records")
        defer { sqlite3_finalize(query) }
        var loaded = LoadedRows()
        var rows: [StoredRow] = []
        var byteCount = 0
        rows.reserveCapacity(256)
        while true {
            let result = sqlite3_step(query)
            if result == SQLITE_DONE { break }
            try check(result)
            guard let key = sqlite3_column_text(query, 0) else { throw failure("记录缺少身份") }
            guard sqlite3_column_int64(query, 3) <= info.id else { throw failure("记录超出已提交代次") }
            guard let value = data(query, 1) else { continue }
            guard let hash = data(query, 2) else { throw failure("记录校验失败") }
            rows.append(StoredRow(key: String(cString: key), value: value, hash: hash))
            byteCount += value.count
            if rows.count == 256 || byteCount >= 4 * 1024 * 1024 {
                try decodeBatch(rows, into: &loaded)
                rows.removeAll(keepingCapacity: true)
                byteCount = 0
            }
        }
        try decodeBatch(rows, into: &loaded)
        return try loaded.snapshot(for: info)
    }

    func load() throws -> ConversationStore.LoadResult {
        missingHead = false
        do {
            let result = try loadLocal()
            replacementRequired = false
            return result
        }
        catch {
            if isReplica { throw error }
            let missingMigratedPrimary: Bool
            if case ConversationStoreError.unsupportedSchemaVersion(2) = error {
                // Only our small migration marker means "the record database is
                // missing". A real schema-2 native archive must not be rolled back.
                missingMigratedPrimary = missingHead && hasExactLegacyGuard(requireProtection: false)
            } else { missingMigratedPrimary = false }
            guard mayRecover(error) || missingMigratedPrimary else { throw error }
            // A different writer can install the record store and its legacy
            // guard after this reader first observed an empty database.
            if missingHead, try readGeneration(0) != nil {
                throw ConversationStoreError.storedGenerationChanged
            }
            let backupURL = directory.appendingPathComponent("previous-records/conversations_records.sqlite")
            guard fileManager.fileExists(atPath: backupURL.path) else { throw error }
            let backup = try previousStore()
            // Read the independent backup's own authoritative generation. Do
            // not silently cascade to an even older backup of the backup.
            let result = try backup.loadLocal()
            guard case .loaded(let value) = result else { throw error }
            // The damaged file may be replaced before the next save or reload.
            closeConnection()
            committed = value
            committedIndex = backup.committedIndex
            replacementRequired = true
            didLoad = true
            var normalized = value
            normalizeLoaded(&normalized)
            return .recoveredFromBackup(normalized, primaryFailureDescription: error.localizedDescription)
        }
    }

    private func previousStore() throws -> ConversationRecordDatabase {
        if let replica { return replica }
        let result = try ConversationRecordDatabase(directory: directory.appendingPathComponent("previous-records"),
                                                   fileManager: fileManager, isReplica: true)
        replica = result
        return result
    }

    /// The UI has already excluded live drafts and edits. Check both durable
    /// generations before unlinking anything, in the writer's primary→replica lock order.
    func withRemovableAttachmentFiles(_ names: Set<String>, perform: (Set<String>) -> Void) throws {
        guard !names.isEmpty, !isReplica, didLoad, !replacementRequired, let committed else { return }
        var unused = names
        for messages in committed.messagesByConversation.values {
            for message in messages where !message.attachments.isEmpty {
                unused.subtract(message.attachments.compactMap { AttachmentStore.persistedLocalReference(for: $0.localURL) })
                if unused.isEmpty { return }
            }
        }
        try withReadTransaction {
            guard let head = try readGeneration(0), head.id > 0, head.id == generation, head.lineage == lineage else { return }
            let folder = directory.appendingPathComponent("previous-records", isDirectory: true)
            let url = folder.appendingPathComponent("conversations_records.sqlite")
            do {
                _ = try fileManager.attributesOfItem(atPath: url.path)
            } catch {
                // Generation one can legitimately have no predecessor.
                if head.id == 1, LegacyConversationStore.isFileNotFound(error) { perform(unused) }
                return
            }
            // A cleanup reader never creates a missing database or repairs a schema.
            let backup = try ConversationRecordDatabase(directory: folder, fileManager: fileManager, isReplica: true)
            var handle: OpaquePointer?
            let code = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
            backup.connection = handle
            try backup.check(code)
            try backup.withReadTransaction {
                let version = try backup.statement("PRAGMA user_version")
                defer { sqlite3_finalize(version) }
                guard sqlite3_step(version) == SQLITE_ROW, sqlite3_column_int(version, 0) == 1,
                      let prior = try backup.readGeneration(0), prior.lineage == head.lineage,
                      prior.id == head.id || prior.id == head.id - 1 else { return }
                if prior.id != head.id {
                    try retainPreviousAttachments(in: backup, previousID: prior.id, currentID: head.id, unused: &unused)
                }
                if !unused.isEmpty { perform(unused) }
            }
        }
    }

    private struct MessageAttachmentReferences: Decodable {
        let id: UUID
        let schemaVersion: Int
        let attachments: [MessageAttachment]
    }

    private func retainPreviousAttachments(in backup: ConversationRecordDatabase, previousID: Int64,
                                           currentID: Int64, unused: inout Set<String>) throws {
        // Unchanged messages have identical references in both generations. The
        // primary retains changed keys, including tombstones, until the next rotation.
        let changed = try statement("SELECT key,generation FROM records WHERE generation>?")
        defer { sqlite3_finalize(changed) }
        try check(sqlite3_bind_int64(changed, 1, previousID))
        let oldRow = try backup.statement("SELECT value,hash,generation FROM records WHERE key=?")
        defer { sqlite3_finalize(oldRow) }
        while !unused.isEmpty {
            let step = sqlite3_step(changed)
            if step == SQLITE_DONE { return }
            try check(step)
            guard let text = sqlite3_column_text(changed, 0), sqlite3_column_int64(changed, 1) <= currentID else { throw failure("记录超出已提交代次") }
            let key = String(cString: text)
            guard key.hasPrefix("m:") else { continue }
            try backup.check(sqlite3_reset(oldRow))
            try backup.bind(key, to: oldRow, at: 1)
            let oldStep = sqlite3_step(oldRow)
            if oldStep == SQLITE_DONE { continue } // Inserted in the current generation.
            try backup.check(oldStep)
            guard sqlite3_column_int64(oldRow, 2) <= previousID else { throw failure("备份记录超过已提交代次") }
            guard let bytes = backup.data(oldRow, 0) else { continue }
            guard backup.digest(bytes) == backup.data(oldRow, 1) else { throw failure("备份来源记录校验失败") }
            let refs = try backup.decoder.decode(MessageAttachmentReferences.self, from: bytes)
            guard key == "m:\(refs.id)", refs.schemaVersion <= ConversationStore.currentSchemaVersion else {
                throw failure("无法核对上一版附件引用")
            }
            unused.subtract(refs.attachments.compactMap { AttachmentStore.persistedLocalReference(for: $0.localURL) })
        }
    }

    private func withReadTransaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN DEFERRED")
        defer { try? execute("ROLLBACK") }
        return try body()
    }

    private func readCurrentSnapshot() throws -> (head: Generation, snapshot: ConversationSnapshot, index: SnapshotIndex)? {
        // Pin the head and all its records together. A recovery check must inspect
        // that same generation even if another connection is waiting to write.
        try withReadTransaction { try decodeCurrentHead() }
    }

    private func decodeCurrentHead() throws -> (head: Generation, snapshot: ConversationSnapshot, index: SnapshotIndex)? {
        guard let head = try readGeneration(0) else { return nil }
        do {
            let decoded = try decodeSnapshot(head)
            return (head, decoded.snapshot, decoded.index)
        } catch {
            if mayRecover(error) { try rejectNewerRecordSchemas(through: head.id) }
            throw error
        }
    }

    /// Only paid on the error path. An unfamiliar field or an earlier bad row
    /// must not hide a valid newer schema and cause an automatic downgrade.
    private func rejectNewerRecordSchemas(through generation: Int64) throws {
        let query = try statement("SELECT key,value,hash FROM records WHERE value IS NOT NULL AND generation<=?")
        defer { sqlite3_finalize(query) }
        try check(sqlite3_bind_int64(query, 1, generation))
        while true {
            let step = sqlite3_step(query)
            if step == SQLITE_DONE { return }
            try check(step)
            guard let text = sqlite3_column_text(query, 0) else { continue }
            let key = String(cString: text)
            guard key == "layout" || key.hasPrefix("c:") || key.hasPrefix("m:"),
                  let bytes = data(query, 1), digest(bytes) == data(query, 2),
                  let version = try? decoder.decode(LegacyConversationStore.SchemaVersionEnvelope.self, from: bytes).schemaVersion,
                  version > ConversationStore.currentSchemaVersion else { continue }
            throw ConversationStoreError.unsupportedSchemaVersion(version)
        }
    }

    private func loadLocal() throws -> ConversationStore.LoadResult {
        try open()
        guard let decoded = try readCurrentSnapshot() else {
            missingHead = true
            // An interrupted initial transaction contains no authoritative new
            // generation. The old reader decides whether retrying is safe.
            #if DEBUG
            try onLegacyImportStepForTesting?(.beforeRead)
            #endif
            let legacyResult = try legacy.load()
            #if DEBUG
            try onLegacyImportStepForTesting?(.beforeWrite)
            #endif
            switch legacyResult {
            case .missing:
                try write(ConversationSnapshot(), authorizedReduction: true, importing: true)
                return .missing
            case .loaded(let snapshot), .recoveredFromBackup(let snapshot, _):
                try write(snapshot, authorizedReduction: true, importing: true)
                missingHead = false
                #if DEBUG
                try onLegacyImportStepForTesting?(.beforeVerification)
                #endif
                guard let verified = try readCurrentSnapshot() else { throw failure("导入提交丢失") }
                let imported = verified.head
                guard imported.id == generation, imported.lineage == lineage else {
                    throw ConversationStoreError.storedGenerationChanged
                }
                let canonical = try decoder.decode(ConversationSnapshot.self, from: encoder.encode(snapshot))
                guard verified.snapshot.conversations == canonical.conversations,
                      verified.snapshot.messagesByConversation == canonical.messagesByConversation else {
                    throw failure("旧存档导入核对失败")
                }
                committed = verified.snapshot; committedIndex = verified.index
                generation = imported.id
                if !isReplica { try prepareInitialBackup(from: imported) }
                didLoad = true
                return legacyResult
            }
        }
        let head = decoded.head
        var snapshot = decoded.snapshot
        committed = snapshot; committedIndex = decoded.index
        generation = head.id; lineage = head.lineage ?? UUID()
        if !isReplica, head.lineage == nil { try prepareInitialBackup(from: head) }
        didLoad = true
        normalizeLoaded(&snapshot)
        return .loaded(snapshot)
    }

    // One-time legacy/4978 upgrade work belongs to store initialization. Normal
    // restarts do not open or decode the backup until a small record update.
    private func prepareInitialBackup(from head: Generation) throws {
        #if DEBUG
        try beforeInitialBackupForTesting?()
        #endif
        try execute("BEGIN IMMEDIATE")
        var didCommit = false
        defer { if !didCommit { try? execute("ROLLBACK") } }
        guard let current = try readGeneration(0), current.id == head.id,
              current.lineage == head.lineage else { throw ConversationStoreError.storedGenerationChanged }
        try updateIndependentBackup(from: current)
        var aligned = current
        aligned.lineage = lineage
        try putGeneration(aligned, slot: 0)
        try execute("COMMIT")
        didCommit = true
    }

    private func normalizeLoaded(_ snapshot: inout ConversationSnapshot) {
        guard !isReplica else { return }
        _ = legacy.normalizeAfterColdStart(&snapshot)
    }

    private func mayRecover(_ error: Error) -> Bool {
        if case ConversationStoreError.invalidSnapshotStructure = error { return true }
        return error is DecodingError
    }

    private func closeConnection() {
        if let connection {
            sqlite3_close(connection)
            self.connection = nil
        }
    }

    /// Recheck the live path, not the original SQLite handle (which may now
    /// refer to a quarantined inode). Never interpret I/O, busy or future-format
    /// errors as evidence of damage.
    private func replaceDamagedPrimary(at source: URL, with replacement: URL) throws {
        let probe = try ConversationRecordDatabase(directory: directory, fileManager: fileManager)
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(source.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        probe.connection = handle
        try probe.check(rc)
        defer { if sqlite3_get_autocommit(handle) == 0 { try? probe.execute("ROLLBACK") } }
        do {
            // A usable SQLite file stays locked through the replacement. A file
            // with a destroyed header cannot accept ordinary SQLite writes.
            try probe.execute("BEGIN EXCLUSIVE")
            let version = try probe.statement("PRAGMA user_version")
            defer { sqlite3_finalize(version) }
            try probe.check(sqlite3_step(version))
            let schema = sqlite3_column_int(version, 0)
            guard schema <= 1 else { throw ConversationStoreError.unsupportedSchemaVersion(Int(schema) + 1000) }
            guard try probe.decodeCurrentHead() == nil, hasExactLegacyGuard(requireProtection: false) else {
                throw ConversationStoreError.storedGenerationChanged
            }
        } catch where mayRecover(error) {
            // Same class of corruption accepted by load(); the replica is locked.
        }

        let journal = directory.appendingPathComponent("conversations_records.sqlite-journal")
        let rejectedJournal = directory.appendingPathComponent("conversations_records.rejected.sqlite-journal")
        var journalOwner: NSNumber?
        if fileManager.fileExists(atPath: journal.path) {
            guard let inode = try fileManager.attributesOfItem(atPath: source.path)[.systemFileNumber] as? NSNumber else {
                throw ConversationStoreError.stagedWriteMismatch
            }
            journalOwner = inode
            if fileManager.fileExists(atPath: rejectedJournal.path) { try fileManager.removeItem(at: rejectedJournal) }
            try fileManager.moveItem(at: journal, to: rejectedJournal)
        }
        do {
            _ = try fileManager.replaceItemAt(source, withItemAt: replacement,
                                              backupItemName: "conversations_records.rejected.sqlite",
                                              options: [.usingNewMetadataOnly, .withoutDeletingBackupItem])
        } catch {
            // A failed replacement can leave the original in quarantine. Its
            // journal may only go back next to that same database file.
            if let journalOwner, let live = try? fileManager.attributesOfItem(atPath: source.path),
               live[.systemFileNumber] as? NSNumber == journalOwner {
                try fileManager.moveItem(at: rejectedJournal, to: journal)
            }
            throw error
        }
    }

    private func promoteRecoveredPrimary(_ recovered: ConversationSnapshot) throws {
        // The independent backup survives primary replacement. Its existing
        // SQLite write lock serializes promotions across processes. Release it
        // before the ordinary save takes the normal primary → backup locks.
        let backup = try previousStore()
        try backup.execute("BEGIN IMMEDIATE")
        defer { try? backup.execute("ROLLBACK") } // no backup rows are changed here
        guard let head = try backup.readGeneration(0), head.id == backup.generation,
              head.lineage == nil || head.lineage == backup.lineage else {
            throw ConversationStoreError.storedGenerationChanged
        }
        let source = directory.appendingPathComponent("conversations_records.sqlite")

        // Finish a new database before disturbing the damaged file. A failed
        // seed leaves both the primary and this instance's fallback usable.
        // The replica lock gives this directory one owner. A later attempt
        // reclaims an incomplete seed left by process termination.
        let scratch = directory.appendingPathComponent(".recovery-staging", isDirectory: true)
        if fileManager.fileExists(atPath: scratch.path) { try fileManager.removeItem(at: scratch) }
        defer { try? fileManager.removeItem(at: scratch) }
        let staged = try ConversationRecordDatabase(directory: scratch, fileManager: fileManager)
        try staged.write(recovered, authorizedReduction: true, importing: true)
        staged.closeConnection()

        try replaceDamagedPrimary(at: source, with: scratch.appendingPathComponent(source.lastPathComponent))
        committed = staged.committed
        committedIndex = staged.committedIndex
        generation = staged.generation
        lineage = staged.lineage
        replacementRequired = false
    }

    @discardableResult
    func save(_ snapshot: ConversationSnapshot, authorizedReduction: Bool,
              validatingIdentity: ((ConversationSaveIdentity) throws -> Void)? = nil) throws -> ConversationSaveIdentity {
        let preparedIndex = SnapshotIndex.prepare(
            snapshot, reusing: committedIndex, committed: committed
        )
        let identity = preparedIndex.identity
        // Reject application-level reductions before even a first load or a
        // recovery promotion. The immutable index belongs to this exact value.
        try validatingIdentity?(identity)
        if !didLoad { _ = try load() }
        if replacementRequired, let recovered = committed {
            try promoteRecoveredPrimary(recovered)
        }
        try write(snapshot, authorizedReduction: authorizedReduction, importing: false,
                  preparedIndex: preparedIndex)
        return identity
    }

    private func write(_ input: ConversationSnapshot, authorizedReduction: Bool, importing: Bool,
                       preparedIndex: SnapshotIndex? = nil) throws {
        #if DEBUG
        let stageStart = CFAbsoluteTimeGetCurrent()
        #endif
        try open()
        var snapshot = input
        if !isReplica { snapshot.updatedAt = .now }
        snapshot.destructiveReductionAuthorized = authorizedReduction ? true : nil
        if committed == nil || importing {
            try LegacyConversationStore.validateSnapshotStructure(snapshot)
        }
        #if DEBUG
        let validationEnd = CFAbsoluteTimeGetCurrent()
        #endif
        var changes: [(String, Data?)]
        let nextIndex: SnapshotIndex
        do {
            let oldConversations = Dictionary(uniqueKeysWithValues: (committed?.conversations ?? []).map { ($0.id, $0) })
            let oldLayout = committedIndex?.layout ?? committed.map { Layout($0) }
            let currentIndex = preparedIndex ?? SnapshotIndex.prepare(snapshot)
            let newLayout = currentIndex.layout
            let oldConversationIDs = committedIndex?.conversationIDs ?? Set(oldConversations.keys)
            let newConversationIDs = currentIndex.conversationIDs
            let oldMessageIDs = committedIndex?.messageIDs ?? Set(oldLayout?.messages.values.joined().map { $0 } ?? [])
            let newMessageIDs = currentIndex.messageIDs
            // Validate topology while deriving the same identities needed by
            // the diff. Unchanged values came from a fully validated commit;
            // changed values are checked below before encoding.
            guard newConversationIDs.count == snapshot.conversations.count,
                  Set(newLayout.messages.keys).isSubset(of: newConversationIDs),
                  newMessageIDs.count == newLayout.messages.values.reduce(0, { $0 + $1.count }) else {
                throw failure("重复身份或不属于任何会话的消息分组")
            }
            let schema = max(snapshot.schemaVersion, snapshot.conversations.map(\.schemaVersion).max() ?? 0)
            guard schema <= ConversationStore.currentSchemaVersion else {
                throw ConversationStoreError.unsupportedSchemaVersion(schema)
            }
            if !authorizedReduction,
               (!oldConversationIDs.isSubset(of: newConversationIDs)
                || !oldMessageIDs.isSubset(of: newMessageIDs)) {
                throw failure("拒绝未授权的聊天或消息减少")
            }
            nextIndex = currentIndex
            changes = []
            if oldLayout != newLayout {
                changes.append(("layout", try encoder.encode(newLayout)))
            }
            for conversation in snapshot.conversations where oldConversations[conversation.id] != conversation {
                changes.append(("c:\(conversation.id)", try encoder.encode(conversation)))
            }
            for (conversationID, messages) in snapshot.messagesByConversation {
                let prior = committed?.messagesByConversation[conversationID] ?? []
                // Identical live buffers prove these value-type rows are still
                // the committed rows. A mutation detaches Swift Array storage;
                // distinct buffers still take the full comparison below. Keep
                // this after the global identity/deletion checks, and never
                // retain pointers or compare entire arrays as a preflight.
                if messages.count == prior.count,
                   messages.withUnsafeBufferPointer({ current in
                       prior.withUnsafeBufferPointer { previous in
                           current.baseAddress == previous.baseAddress
                       }
                   }) {
                    continue
                }
                if oldLayout?.messages[conversationID] == newLayout.messages[conversationID] {
                    // Stable order is the common streaming/edit path. Compare
                    // the actual values directly instead of constructing two
                    // global dictionaries containing every large ChatMessage.
                    for index in messages.indices where prior[index] != messages[index] {
                        let message = messages[index]
                        changes.append(("m:\(message.id)", try encodeChangedMessage(message, conversationID: conversationID)))
                    }
                } else {
                    // Insert/delete/reorder needs only a lightweight ID->index
                    // map for this conversation, not copies of all messages.
                    let positions = Dictionary(uniqueKeysWithValues: prior.enumerated().map { ($0.element.id, $0.offset) })
                    for message in messages {
                        if let index = positions[message.id], prior[index] == message { continue }
                        changes.append(("m:\(message.id)", try encodeChangedMessage(message, conversationID: conversationID)))
                    }
                }
            }
            for id in oldConversationIDs.subtracting(newConversationIDs) { changes.append(("c:\(id)", nil)) }
            for id in oldMessageIDs.subtracting(newMessageIDs) { changes.append(("m:\(id)", nil)) }
        }
        lastChangedRecordCount = changes.count
        lastEncodedByteCount = changes.reduce(0) { $0 + ($1.1?.count ?? 0) }

        #if DEBUG
        let diffEnd = CFAbsoluteTimeGetCurrent()
        #endif
        // Seed is durably verified before the first new-format mutation. A v1
        // reader sees schema 2 and refuses downgrade instead of loading stale
        // migration data and overwriting newer chats.
        if !importing, !isReplica { try installLegacyGuard() }
        try execute("BEGIN IMMEDIATE")
        var committedTransaction = false
        defer { if !committedTransaction { try? execute("ROLLBACK") } }
        let currentHead = try readGeneration(0)
        guard (currentHead?.id ?? 0) == generation,
              currentHead?.lineage == nil || currentHead?.lineage == lineage else {
            throw ConversationStoreError.storedGenerationChanged
        }
        #if DEBUG
        let replicaStart = CFAbsoluteTimeGetCurrent()
        #endif
        if !importing, !isReplica, let currentHead {
            // The primary lock and generation check precede backup changes.
            // Read only records changed since the backup's durable generation.
            try updateIndependentBackup(from: currentHead)
        }
        #if DEBUG
        let replicaEnd = CFAbsoluteTimeGetCurrent()
        #endif
        let nextGeneration = generation + 1
        // Retire 4978's redundant in-file history only after the independent
        // backup is durable. Keep its nullable columns for 4978 compatibility.
        try execute("DELETE FROM records WHERE value IS NULL; UPDATE records SET prior=NULL,prior_hash=NULL WHERE prior IS NOT NULL;")
        try execute("DELETE FROM generations WHERE slot=1;")
        try put(changes, generation: nextGeneration)
        try putGeneration(Generation(id: nextGeneration, createdAt: snapshot.createdAt,
                                     updatedAt: snapshot.updatedAt,
                                     destructiveReductionAuthorized: snapshot.destructiveReductionAuthorized,
                                     lineage: lineage), slot: 0)
        #if DEBUG
        if failBeforeCommitForTesting { throw failure("模拟提交前失败") }
        #endif
        try execute("COMMIT")
        committedTransaction = true
        committed = snapshot; committedIndex = nextIndex
        generation = nextGeneration; didLoad = true
        #if DEBUG
        lastStageTimings = ["validation": (validationEnd - stageStart) * 1000,
                            "diff": (diffEnd - validationEnd) * 1000,
                            "prepare": (replicaStart - diffEnd) * 1000,
                            "replica": (replicaEnd - replicaStart) * 1000,
                            "commit": (CFAbsoluteTimeGetCurrent() - replicaEnd) * 1000]
        #endif
    }

    private func updateIndependentBackup(from head: Generation) throws {
        #if DEBUG
        let started = CFAbsoluteTimeGetCurrent()
        lastReplicaRecordCount = 0
        lastReplicaStageTimings = [:]
        #endif
        let backup = try previousStore()
        try backup.open()
        try backup.execute("BEGIN IMMEDIATE")
        var didCommit = false
        defer { if !didCommit { try? backup.execute("ROLLBACK") } }
        let previous = try backup.readGeneration(0)
        let sameLineage = head.lineage != nil && previous?.lineage == head.lineage
        if sameLineage, let previous, previous.id > head.id {
            throw failure("备份比主存档更新，拒绝覆盖")
        }
        if sameLineage, previous?.id == head.id {
            // A preceding attempt may have committed the backup, then failed
            // before committing the primary. Its backup is already correct.
            try backup.execute("COMMIT")
            didCommit = true
            return
        }
        let incremental = sameLineage && previous?.id == head.id - 1
        if !incremental {
            // First migration, a missing backup, or a rebuilt primary needs one
            // full seed. Copy encoded rows directly; do not decode chat bodies.
            try backup.execute("DELETE FROM records; DELETE FROM generations;")
        }
        let query = try statement(incremental
            ? "SELECT key,value,hash,generation FROM records WHERE generation>\(previous!.id)"
            : "SELECT key,value,hash,generation FROM records WHERE value IS NOT NULL")
        defer { sqlite3_finalize(query) }
        while true {
            let code = sqlite3_step(query)
            if code == SQLITE_DONE { break }
            try check(code)
            guard let rawKey = sqlite3_column_text(query, 0),
                  sqlite3_column_int64(query, 3) <= head.id else {
                throw failure("备份来源记录无效")
            }
            let bytes = data(query, 1)
            guard bytes.map(digest) == data(query, 2) else { throw failure("备份来源记录校验失败") }
            try backup.put([(String(cString: rawKey), bytes)], generation: head.id)
            #if DEBUG
            lastReplicaRecordCount += 1
            #endif
        }
        var aligned = head
        aligned.lineage = lineage
        try backup.putGeneration(aligned, slot: 0)
        try backup.execute("COMMIT")
        didCommit = true
        #if DEBUG
        lastReplicaStageTimings = ["total": (CFAbsoluteTimeGetCurrent() - started) * 1000]
        #endif
    }

    private func encodeChangedMessage(_ message: ChatMessage, conversationID: UUID) throws -> Data {
        guard message.conversationID == conversationID else { throw failure("消息所属会话与分组不一致") }
        guard message.schemaVersion <= ConversationStore.currentSchemaVersion else {
            throw ConversationStoreError.unsupportedSchemaVersion(message.schemaVersion)
        }
        return try encoder.encode(message)
    }

    private func put(_ changes: [(String, Data?)], generation: Int64) throws {
        let query = try statement("""
            INSERT INTO records(key,value,hash,generation) VALUES(?,?,?,?)
            ON CONFLICT(key) DO UPDATE SET value=excluded.value,hash=excluded.hash,generation=excluded.generation
            """)
        let deletion = try statement("DELETE FROM records WHERE key=?")
        defer { sqlite3_finalize(query); sqlite3_finalize(deletion) }
        for (key, bytes) in changes {
            if bytes == nil && isReplica {
                sqlite3_reset(deletion); sqlite3_clear_bindings(deletion)
                try bind(key, to: deletion, at: 1)
                try check(sqlite3_step(deletion))
                continue
            }
            sqlite3_reset(query); sqlite3_clear_bindings(query)
            try bind(key, to: query, at: 1)
            try bind(bytes, to: query, at: 2)
            try bind(bytes.map(digest), to: query, at: 3)
            try check(sqlite3_bind_int64(query, 4, generation))
            try check(sqlite3_step(query))
        }
    }
    private static let legacyGuardMarker = Data("{\"schemaVersion\":2,\"storage\":\"conversations_records.sqlite\"}".utf8)
    private var legacyGuardURL: URL { directory.appendingPathComponent("conversations_v1.json") }

    private func installLegacyGuard() throws {
        // After initial installation do not read, hash or rewrite the legacy
        // file on every save. Ownership is checked by the database generation.
        if legacyGuardInstalled { return }
        if !hasExactLegacyGuard(requireProtection: true) {
            try Self.legacyGuardMarker.write(to: legacyGuardURL, options: [.atomic, .completeFileProtectionUnlessOpen])
            guard try Data(contentsOf: legacyGuardURL) == Self.legacyGuardMarker else { throw failure("旧版本保护写入失败") }
        }
        legacyGuardInstalled = true
    }
    private func hasExactLegacyGuard(requireProtection: Bool) -> Bool {
        let url = legacyGuardURL, marker = Self.legacyGuardMarker
        // Bound the read even when a replacement is a large native archive.
        do {
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  attributes[.size] as? NSNumber == NSNumber(value: marker.count),
                  !requireProtection || attributes[.protectionKey] as? FileProtectionType == .completeUnlessOpen else { return false }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            return try file.read(upToCount: marker.count + 1) == marker
        } catch {
            return false
        }
    }
    private var legacyGuardInstalled = false
}

/// The record writer emits UTC ISO 8601 timestamps with second precision.
/// Decode that common spelling directly, while keeping Foundation's original
/// ISO 8601 strategy for every other representation and validation failure.
enum ConversationRecordDateDecoder {
    static func decode(_ decoder: Decoder) throws -> Date {
        let value = try decoder.singleValueContainer().decode(String.self)
        if let date = canonicalUTC(value) { return date }
        let fallback = JSONDecoder()
        fallback.dateDecodingStrategy = .iso8601
        do {
            return try fallback.decode(Date.self, from: JSONEncoder().encode(value))
        } catch DecodingError.dataCorrupted(let context) {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: context.debugDescription,
                underlyingError: context.underlyingError
            ))
        }
    }

    static func canonicalUTC(_ value: String) -> Date? {
        value.utf8.withContiguousStorageIfAvailable { bytes -> Date? in
            guard bytes.count == 20, bytes[4] == 45, bytes[7] == 45,
                  bytes[10] == 84, bytes[13] == 58, bytes[16] == 58,
                  bytes[19] == 90 else { return nil }
            func number(_ start: Int, _ count: Int) -> Int? {
                var result = 0
                for index in start..<(start + count) {
                    let digit = bytes[index]
                    guard digit >= 48, digit <= 57 else { return nil }
                    result = result * 10 + Int(digit - 48)
                }
                return result
            }
            guard let year = number(0, 4), year >= 1970,
                  let month = number(5, 2), (1...12).contains(month),
                  let day = number(8, 2), day >= 1,
                  let hour = number(11, 2), hour < 24,
                  let minute = number(14, 2), minute < 60,
                  let second = number(17, 2), second < 60 else { return nil }
            let leap = year.isMultiple(of: 4)
                && (!year.isMultiple(of: 100) || year.isMultiple(of: 400))
            let maximumDay: Int
            switch month {
            case 2: maximumDay = leap ? 29 : 28
            case 4, 6, 9, 11: maximumDay = 30
            default: maximumDay = 31
            }
            guard day <= maximumDay else { return nil }

            // Gregorian civil days since 1970-01-01. Restricting the fast path
            // to 1970...9999 keeps all divisions nonnegative and all resulting
            // integer seconds exactly representable by Date's Double storage.
            let adjustedYear = year - (month <= 2 ? 1 : 0)
            let era = adjustedYear / 400
            let yearOfEra = adjustedYear - era * 400
            let marchMonth = month + (month > 2 ? -3 : 9)
            let dayOfYear = (153 * marchMonth + 2) / 5 + day - 1
            let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
            let days = era * 146_097 + dayOfEra - 719_468
            let seconds = days * 86_400 + hour * 3_600 + minute * 60 + second
            return Date(timeIntervalSince1970: Double(seconds))
        } ?? nil
    }
}

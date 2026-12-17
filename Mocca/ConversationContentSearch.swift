import Foundation

/// Value snapshots share their existing storage until a writer changes it.
/// Capturing one does not walk or prepare the entire history on the main actor.
struct ConversationContentSearchSnapshot: Sendable {
    let conversations: [Conversation]
    let messagesByConversation: [UUID: [ChatMessage]]
}

enum ConversationContentSearch {
    enum Kind: Hashable, Sendable { case all, single, group }
    enum Field: Hashable, Sendable { case both, body, title }
    enum Author: Hashable, Sendable { case anyone, me, assistants, member(String) }

    struct Filter: Equatable, Sendable {
        var field: Field = .both
        var author: Author = .anyone
        var assistantID: String?
        var groupID: UUID?
    }

    struct Request: Equatable, Sendable {
        var query: String
        var kind: Kind
        var filter: Filter
        var needsMessages: Bool { !query.isEmpty && filter.field != .title }
    }

    /// Constructed only for visible results. Limit the context before folding
    /// whitespace so blank lines cannot push the hit outside a two-line row.
    struct Excerpt {
        let text: String
        let keyword: String

        init(_ source: String, match: Range<String.Index>, before: Int = 8) {
            let start = source.index(match.lowerBound, offsetBy: -before, limitedBy: source.startIndex) ?? source.startIndex
            let token = source[match].prefix(80)
            let end = token.endIndex < match.upperBound ? token.endIndex
                : (source.index(match.upperBound, offsetBy: 55, limitedBy: source.endIndex) ?? source.endIndex)
            func singleLine(_ part: Substring) -> String {
                part.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            keyword = singleLine(token)
            text = (start > source.startIndex ? "…" : "") + singleLine(source[start..<end])
                + (end < source.endIndex ? "…" : "")
        }
    }

    /// Only retain the matched strings and ranges. No message/attachment
    /// copies, regex passes over whole messages or avatar loads for hidden hits.
    struct Hit: Identifiable, Sendable {
        let id: UUID
        let isUser: Bool
        let authorID: String?
        let date: Date
        let text: String
        let match: Range<String.Index>

        var excerpt: Excerpt { Excerpt(text, match: match) }
    }
    struct Row: Identifiable, Sendable {
        let id: UUID
        let title: String
        let titleMatch: Range<String.Index>?
        let owner: String?
        let date: Date
        let hits: [Hit]
    }
    struct Results: Sendable {
        var singles: [Row] = []
        var groups: [Row] = []
        var messages = 0
        var titles = 0
        var count: Int { singles.count + groups.count }
    }

    static func search(_ snapshot: ConversationContentSearchSnapshot, request: Request,
                       assistantIDs: Set<String>, defaultTitle: String) async throws -> Results {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try matches(in: snapshot, request: request, assistantIDs: assistantIDs, defaultTitle: defaultTitle)
        }
        return try await withTaskCancellationHandler {
            let results = try await worker.value
            try Task.checkCancellation()
            return results
        } onCancel: { worker.cancel() }
    }

    private static func matches(in snapshot: ConversationContentSearchSnapshot, request: Request,
                                assistantIDs: Set<String>, defaultTitle: String) throws -> Results {
        let query = request.query, filter = request.filter
        let locale = Locale.current
        // Chinese text and digits need no case folding. Preserve localized
        // matching for alphabetic queries, including accents and mixed text.
        let literal = query.unicodeScalars.allSatisfy {
            (0x4E00...0x9FFF).contains($0.value) || (48...57).contains($0.value)
        }
        func match(_ text: String) -> Range<String.Index>? {
            let exact = text.range(of: query, options: .literal)
            if literal || exact != nil { return exact }
            return text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], locale: locale)
        }
        var results = Results()
        for c in snapshot.conversations {
            try Task.checkCancellation()
            let group = c.groupAssistantIDs.count >= 2
            if request.kind == .single && group || request.kind == .group && !group { continue }
            if let selected = filter.assistantID, group || c.assistantID != selected { continue }
            if let selected = filter.groupID, !group || c.id != selected { continue }
            let title = c.title == Conversation.defaultTitle ? defaultTitle : c.title
            let titleMatch = !query.isEmpty && filter.field != .body && filter.author == .anyone ? match(title) : nil
            var hits: [Hit] = []
            if request.needsMessages, let messages = snapshot.messagesByConversation[c.id] {
                func visit(_ i: Int) throws {
                    try Task.checkCancellation()
                    let m = messages[i]
                    guard m.role == .user || m.role == .assistant, m.isPendingUserSend != true else { return }
                    let user = m.role == .user
                    if filter.author == .me && !user || filter.author == .assistants && user { return }
                    let text = m.textForReading
                    guard let range = match(text) else { return }
                    let author: String?
                    if user { author = nil }
                    else if let id = m.groupID, assistantIDs.contains(id) { author = id }
                    else {
                        author = SearchResultAuthorResolver.assistantID(
                            messageAuthorID: m.groupID, messageID: m.id.uuidString,
                            conversationAssistantID: c.assistantID, isGroupChat: group, availableAssistantIDs: assistantIDs)
                    }
                    if case .member(let id) = filter.author, author != id { return }
                    hits.append(Hit(id: m.id, isUser: user, authorID: author, date: m.createdAt, text: text, match: range))
                }
                // The usual history has no branches. Avoid building UUID
                // strings and a hash table for every message on each keypress.
                if try needsProjection(messages) {
                    for i in try selectedIndices(messages, selections: c.versionSelections).reversed() { try visit(i) }
                } else {
                    for i in messages.indices.reversed() { try visit(i) }
                }
            }
            guard query.isEmpty || titleMatch != nil || !hits.isEmpty else { continue }
            let row = Row(id: c.id, title: title, titleMatch: titleMatch, owner: c.assistantID,
                          date: c.updatedAt, hits: hits)
            if group { results.groups.append(row) } else { results.singles.append(row) }
            results.messages += hits.count
            if titleMatch != nil { results.titles += 1 }
        }
        func recent(_ l: Row, _ r: Row) -> Bool {
            if l.date != r.date { return l.date > r.date }
            return l.id.uuidString < r.id.uuidString
        }
        try Task.checkCancellation()
        results.singles.sort(by: recent)
        results.groups.sort(by: recent)
        return results
    }

    private static func needsProjection(_ messages: [ChatMessage]) throws -> Bool {
        for i in messages.indices {
            if i.isMultiple(of: 128) { try Task.checkCancellation() }
            if messages[i].versionGroupID != nil { return true }
        }
        return false
    }

    private static func selectedIndices(_ messages: [ChatMessage], selections: [String: Int]) throws -> [Int] {
        // Match AppModel.selectedMessageProjection's logical order, explicit
        // versions and date/ID tie breaks. Keep parity tests against that code;
        // searching must not change the transcript's main-actor cache or make
        // hidden regenerated replies searchable.
        func precedes(_ lhs: ChatMessage, _ rhs: ChatMessage) -> Bool {
            if lhs.version != rhs.version { return lhs.version < rhs.version }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        var order: [String] = []
        var selectedIndices: [String: Int] = [:]
        for (index, message) in messages.enumerated() {
            try Task.checkCancellation()
            let key = message.versionGroupKey
            guard let previous = selectedIndices[key] else {
                order.append(key)
                selectedIndices[key] = index
                continue
            }
            let selected = messages[previous]
            let requestedVersion = selections[key]
            let shouldReplace: Bool
            if message.version == requestedVersion {
                shouldReplace = selected.version != requestedVersion || precedes(message, selected)
            } else {
                shouldReplace = selected.version != requestedVersion && !precedes(message, selected)
            }
            if shouldReplace { selectedIndices[key] = index }
        }
        return order.compactMap { selectedIndices[$0] }
    }
}

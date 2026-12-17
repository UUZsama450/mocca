import Foundation

/// Display data for a provider's own search. Never a client function call, prompt
/// extension, or part of the assistant's Markdown. Only persist public link data.
struct NativeSearchSource: Codable, Hashable, Sendable {
    let url: String
    var title: String
    var isCitation: Bool
    var referenceIDs: [String]

    static func destination(_ raw: String) -> URL? {
        guard raw.utf8.count <= 8_192,
              !raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.user == nil, url.password == nil,
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    init?(_ object: [String: Any], cited: Bool, referenceID: String? = nil) {
        let link = object["url_citation"] as? [String: Any] ?? object
        guard let raw = (link["url"] ?? link["uri"]) as? String,
              let page = Self.destination(raw) else { return nil }
        url = page.absoluteString
        title = String((link["title"] as? String ?? "").prefix(512))
            .components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        isCitation = cited && link["uncited"] as? Bool != true && object["uncited"] as? Bool != true
        referenceIDs = []
        if let referenceID, !referenceID.isEmpty, referenceID.utf8.count <= 128 {
            referenceIDs.append(referenceID)
        }
    }
}

struct NativeSearchSummary: Codable, Hashable, Sendable {
    enum Phase: String, Codable {
        case sources, searching, completed, failed, interrupted
    }

    var phase: Phase = .sources
    var queryCount: Int?
    private(set) var sources: [NativeSearchSource] = []

    mutating func add(_ source: NativeSearchSource) {
        if let i = sources.firstIndex(where: { $0.url == source.url }) {
            if sources[i].title.isEmpty || (source.isCitation && !sources[i].isCitation && !source.title.isEmpty) {
                sources[i].title = source.title
            }
            if source.isCitation { sources[i].isCitation = true }
            for id in source.referenceIDs where sources[i].referenceIDs.count < 8 && !sources[i].referenceIDs.contains(id) {
                sources[i].referenceIDs.append(id)
            }
        } else {
            // Bound per-message metadata without crowding out explicitly cited links.
            if sources.count >= 64 {
                guard source.isCitation, let index = sources.lastIndex(where: { !$0.isCitation }) else { return }
                sources.remove(at: index)
            }
            sources.append(source)
        }
    }

    mutating func interruptIfRunning() {
        if phase == .searching { phase = .interrupted }
    }

    /// Each provider reply is a snapshot. Only combine distinct HTTP rounds,
    /// never add counters from successive events describing the same search.
    func following(_ previous: Self?) -> Self {
        guard var result = previous else { return self }
        for source in sources { result.add(source) }
        if phase != .sources {
            if let a = result.queryCount, let b = queryCount {
                result.queryCount = min(a, 1_000_000) + min(b, 1_000_000)
            } else if result.phase == .sources {
                result.queryCount = queryCount
            } else {
                result.queryCount = nil
            }
            result.phase = phase
        }
        return result
    }
}

/// One instance per HTTP stream. Keep call identity transient. A provider can
/// send a start, deltas, a completed item and a final snapshot for one call.
struct NativeSearchObserver {
    typealias Object = [String: Any]
    private var report = NativeSearchSummary()
    private var published: NativeSearchSummary?
    private var responseIDs: [Int: String] = [:]
    private var running = Set<String>()
    private var ended = Set<String>()
    private var didComplete = false
    private var didFail = false
    private var googleChunks: [String?] = []
    private var googleCitations = Set<Int>()

    // Some proxies omit the ID on one of the item lifecycle events.
    private mutating func responseID(_ raw: Any?, at index: Int) -> String {
        let fallback = "#\(index)"
        guard let id = raw as? String, !id.isEmpty else { return responseIDs[index] ?? fallback }
        responseIDs[index] = id
        if running.remove(fallback) != nil { running.insert(id) }
        if ended.remove(fallback) != nil { ended.insert(id) }
        return id
    }

    private mutating func start(_ id: String) {
        guard !ended.contains(id) else { return }
        running.insert(id)
    }

    private mutating func end(_ id: String, failed: Bool = false) {
        running.remove(id)
        ended.insert(id)
        if failed { didFail = true } else { didComplete = true }
    }

    private mutating func count(_ value: Any?) {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let n = value as? Int, (1...1_000_000).contains(n) else { return }
        report.queryCount = max(report.queryCount ?? 0, n)
        if !didFail { didComplete = true }
    }

    private mutating func usage(_ raw: Any?) {
        guard let usage = raw as? Object else { return }
        for key in ["server_tool_use_details", "server_tool_use"] {
            if let details = usage[key] as? Object { count(details["web_search_requests"]) }
        }
    }

    private mutating func add(_ raw: Object, cited: Bool, referenceID: String? = nil) {
        if let source = NativeSearchSource(raw, cited: cited, referenceID: referenceID) {
            report.add(source)
        }
    }

    private mutating func annotations(_ raw: Any?) {
        guard let items = raw as? [Object] else { return }
        for item in items where item["type"] as? String == "url_citation"
            || item["url_citation"] is Object || item["type"] == nil {
            add(item, cited: true)
        }
    }

    private mutating func changed(final: Bool = false) -> NativeSearchSummary? {
        guard !running.isEmpty || didComplete || didFail || !report.sources.isEmpty else { return nil }
        if !running.isEmpty && !final {
            report.phase = .searching
        } else if didComplete {
            report.phase = .completed
        } else if didFail {
            report.phase = .failed
        } else if !running.isEmpty {
            report.phase = .interrupted
        } else {
            report.phase = .sources
        }
        guard report != published else { return nil }
        published = report
        return report
    }

    mutating func responses(_ event: Object) -> NativeSearchSummary? {
        guard let type = event["type"] as? String else { return nil }
        let index = event["output_index"] as? Int ?? 0
        switch type {
        case "response.web_search_call.in_progress", "response.web_search_call.searching":
            start(responseID(event["item_id"], at: index))
        case "response.web_search_call.completed", "response.web_search_call.failed":
            end(responseID(event["item_id"], at: index), failed: type.hasSuffix(".failed"))
        case "response.output_item.added", "response.output_item.done":
            if let item = event["item"] as? Object {
                responseItem(item, index: index, done: type.hasSuffix(".done"))
            }
        case "response.output_text.annotation.added":
            if let value = event["annotation"] as? Object { annotations([value]) }
        case "response.content_part.done":
            if let part = event["part"] as? Object { annotations(part["annotations"]) }
        case "response.completed", "response.incomplete":
            if let response = event["response"] as? Object {
                for (i, item) in ((response["output"] as? [Object]) ?? []).enumerated() {
                    responseItem(item, index: i, done: true)
                }
                usage(response["usage"])
            }
            return changed(final: true)
        default:
            return nil
        }
        return changed()
    }

    private mutating func responseItem(_ item: Object, index: Int, done: Bool) {
        switch item["type"] as? String {
        case "web_search_call", "openrouter:web_search":
            let id = responseID(item["id"], at: index)
            switch item["status"] as? String {
            case "failed", "cancelled", "incomplete": end(id, failed: true)
            case "completed": end(id)
            case "in_progress", "searching": start(id)
            default: if done { end(id) } else { start(id) }
            }
            if let action = item["action"] as? Object {
                add(action, cited: false)
                for source in action["sources"] as? [Object] ?? [] { add(source, cited: false) }
            }
        case "message":
            for part in item["content"] as? [Object] ?? [] { annotations(part["annotations"]) }
        default: break
        }
    }

    mutating func chat(_ event: Object) -> NativeSearchSummary? {
        let choice = (event["choices"] as? [Object])?.first
        let delta = (choice?["delta"] ?? choice?["message"]) as? Object
        guard event["usage"] is Object || delta?["annotations"] != nil else { return nil }
        usage(event["usage"])
        annotations(delta?["annotations"])
        return changed()
    }

    mutating func claude(_ event: Object) -> NativeSearchSummary? {
        switch event["type"] as? String {
        case "content_block_start":
            guard let block = event["content_block"] as? Object else { return nil }
            switch block["type"] as? String {
            case "server_tool_use" where block["name"] as? String == "web_search":
                start(block["id"] as? String ?? "web_search")
            case "web_search_tool_result":
                let error = (block["content"] as? Object)?["type"] as? String == "web_search_tool_result_error"
                end(block["tool_use_id"] as? String ?? "web_search", failed: error || block["is_error"] as? Bool == true)
                for item in block["content"] as? [Object] ?? [] { add(item, cited: false) }
            case "text":
                for item in block["citations"] as? [Object] ?? [] { add(item, cited: true) }
            default: return nil
            }
        case "content_block_delta":
            guard let delta = event["delta"] as? Object, delta["type"] as? String == "citations_delta",
                  let citation = delta["citation"] as? Object else { return nil }
            add(citation, cited: true)
            // Some Messages gateways omit the result block. A typed search
            // citation can settle a single pending call, never a different one.
            if citation["type"] as? String == "web_search_result_location",
               running.count == 1, let id = running.first,
               citation["tool_use_id"] == nil || citation["tool_use_id"] as? String == id,
               NativeSearchSource(citation, cited: true) != nil {
                end(id)
            }
        case "message_start":
            usage((event["message"] as? Object)?["usage"])
        case "message_delta":
            usage(event["usage"])
        case "message_stop":
            return changed(final: true)
        default: return nil
        }
        return changed()
    }

    mutating func google(_ candidate: Object) -> NativeSearchSummary? {
        let content = candidate["content"] as? Object
        for part in content?["parts"] as? [Object] ?? [] {
            for key in ["toolCall", "toolResponse"] {
                guard let tool = part[key] as? Object else { continue }
                let id = tool["id"] as? String ?? "google_search"
                let name = tool["toolType"] as? String
                guard name == "GOOGLE_SEARCH_WEB" || name == "GOOGLE_SEARCH_IMAGE"
                        || (key == "toolResponse" && running.contains(id)) else { continue }
                if key == "toolCall" {
                    start(id)
                } else {
                    end(id, failed: (tool["response"] as? Object)?["error"] != nil)
                }
            }
        }
        if let metadata = candidate["groundingMetadata"] as? Object {
            if let queries = metadata["webSearchQueries"] as? [String],
               queries.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                didComplete = true
            }
            // In a stream, indices are relative to all chunks received so far,
            // including non-web chunks. Supports can arrive in a later frame.
            for chunk in metadata["groundingChunks"] as? [Object] ?? [] where googleChunks.count < 1024 {
                let source = (chunk["web"] as? Object).flatMap { NativeSearchSource($0, cited: false) }
                googleChunks.append(source?.url)
                if let source { report.add(source) }
            }
            for support in metadata["groundingSupports"] as? [Object] ?? [] {
                for index in support["groundingChunkIndices"] as? [Int] ?? [] where (0..<1024).contains(index) {
                    googleCitations.insert(index)
                }
            }
            for index in googleCitations where index < googleChunks.count {
                if let url = googleChunks[index] { add(["url": url], cited: true) }
            }
        }
        return changed(final: candidate["finishReason"] != nil)
    }

    mutating func mistralExecution(
        name: String, id: String, done: Bool, failed: Bool, results: Any?
    ) -> NativeSearchSummary? {
        guard name == "web_search" || name == "web_search_premium" else { return nil }
        if done {
            end(id, failed: failed)
            if let sources = results as? [String: Object] {
                let sorted = sources.prefix(256).sorted {
                    ($0.value["rank"] as? Int ?? Int.max, $0.key) < ($1.value["rank"] as? Int ?? Int.max, $1.key)
                }
                for (key, value) in sorted { add(value, cited: false, referenceID: key) }
            } else if let sources = results as? [Object] {
                for value in sources { add(value, cited: false, referenceID: value["ref_id"] as? String) }
            }
        } else {
            start(id)
        }
        return changed()
    }

    mutating func mistralReference(_ part: Object) -> NativeSearchSummary? {
        add(part, cited: true, referenceID: part["ref_id"] as? String)
        return changed()
    }

    mutating func mistralFinish(_ usage: Object?) -> NativeSearchSummary? {
        if let connectors = usage?["connectors"] as? Object {
            let total = ["web_search", "web_search_premium"]
                .compactMap { connectors[$0] as? Int }.filter { (1...1_000_000).contains($0) }.reduce(0, +)
            count(total)
        }
        return changed(final: true)
    }
}

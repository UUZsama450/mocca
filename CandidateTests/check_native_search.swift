// xcrun swiftc -parse-as-library Mocca/NativeWebSearch.swift CandidateTests/check_native_search.swift -o /tmp/mocca-native-search
import Foundation

@main struct NativeSearchChecks {
    typealias Object = [String: Any]

    static func main() throws {
        var checks = 0
        func expect(_ value: Bool, _ message: String) {
            checks += 1
            precondition(value, message)
        }
        let url = "https://example.org/A?ref=1"
        let citation: Object = ["type": "url_citation", "url": url, "title": "A [title]"]
        let annotation: Object = ["type": "response.output_text.annotation.added", "annotation": citation]
        func event(_ stage: String, _ id: String, _ index: Int = 0) -> Object {
            ["type": "response.web_search_call." + stage, "item_id": id, "output_index": index]
        }
        func item(_ type: String, _ id: String, _ status: String, _ index: Int = 0) -> Object {
            ["type": "response.output_item." + (status == "in_progress" ? "added" : "done"),
             "output_index": index, "item": ["type": type, "id": id, "status": status]]
        }
        func usage(_ n: Any) -> Object {
            ["choices": [], "usage": ["server_tool_use_details": ["web_search_requests": n]]]
        }
        var o = NativeSearchObserver()
        expect(o.responses(["type": "response.in_progress"]) == nil, "generic progress")
        expect(o.responses(["type": "response.reasoning_text.delta", "delta": "web_search"]) == nil, "reasoning is not search")
        expect(o.responses(item("function_call", "fake", "in_progress")) == nil, "client call stays separate")
        var active = o.responses(item("web_search_call", "a", "in_progress"))!
        expect(active.phase == .searching && active.sources.isEmpty, "first search signal")
        expect(o.responses(event("in_progress", "a")) == nil && o.responses(event("searching", "a")) == nil, "one start")
        expect(o.responses(event("in_progress", "b", 1)) == nil, "same visible state with two searches")
        expect(o.responses(event("completed", "a")) == nil, "concurrent search still running")
        expect(o.responses(item("web_search_call", "a", "completed")) == nil, "duplicate completion")
        expect(o.responses(event("completed", "b", 1))?.phase == .completed, "last search closes")
        expect(o.responses(event("searching", "a")) == nil, "stale event cannot reopen")
        let source = o.responses(annotation)!
        expect(source.sources.map(\.url) == [url] && source.sources.first?.isCitation == true, "source kept separately")
        let full: Object = ["type": "message", "content": [["type": "output_text", "annotations": [citation]]]]
        expect(o.responses(["type": "response.completed", "response": ["output": [full]]]) == nil, "no repeated annotation")
        active.interruptIfRunning()
        expect(active.phase == .interrupted, "stop clears spinner")
        let saved = try JSONEncoder().encode(source)
        let decoded = try JSONDecoder().decode(NativeSearchSummary.self, from: saved)
        expect(decoded == source, "storage round trip")

        var incomplete = NativeSearchObserver()
        _ = incomplete.responses(["type": "response.web_search_call.searching", "output_index": 4])
        expect(incomplete.responses(item("web_search_call", "present", "completed", 4))?.phase == .completed,
               "map anonymous progress to identified item")
        expect(incomplete.responses(["type": "response.web_search_call.in_progress", "output_index": 4]) == nil,
               "unidentified stale frame cannot reopen a completed item")
        var chat = NativeSearchObserver()
        expect(chat.chat(usage(0)) == nil, "zero queries")
        expect(chat.chat(usage(true)) == nil, "booleans do not count as search")
        expect(chat.chat(usage(-1)) == nil, "reject negative usage")
        expect(chat.chat(["usage": ["server_tool_use_details": ["tool_calls_executed": 3]]]) == nil, "other server tools")
        expect(chat.chat(["choices": [["delta": ["content": "I searched online"]]]]) == nil, "no text heuristics")
        let unused: Object = ["url": url, "title": "unused", "uncited": true]
        let chunk: Object = ["choices": [["delta": ["annotations": [["type": "url_citation", "url_citation": unused]]]]]]
        let candidates = chat.chat(chunk)!
        expect(candidates.phase == .sources && !candidates.sources[0].isCitation, "unreferenced results cannot become citations")
        let finished = chat.chat(usage(1))!
        expect(finished.queryCount == 1 && finished.phase == .completed, "late usage without live progress")
        expect(chat.chat(usage(1)) == nil, "no repeated usage")
        var proxy = NativeSearchObserver()
        expect(proxy.responses(item("openrouter:web_search", "s", "in_progress"))?.phase == .searching, "OpenRouter Responses")
        expect(proxy.responses(item("openrouter:web_search", "s", "completed"))?.phase == .completed, "server search completed")
        let promoted = proxy.responses(annotation)!.following(finished)
        expect(promoted.sources.count == 1 && promoted.sources[0].isCitation && promoted.sources[0].title == "A [title]", "cross-round promotion")
        expect(promoted.queryCount == nil, "no invented count")
        expect(proxy.chat(usage(2))!.following(finished).queryCount == 3, "distinct rounds only")

        var claude = NativeSearchObserver()
        func block(_ b: Object) -> Object { ["type": "content_block_start", "content_block": b] }
        expect(claude.claude(block(["type": "tool_use", "name": "web_search"])) == nil, "client tool named web_search")
        expect(claude.claude(block(["type": "server_tool_use", "name": "code_execution"])) == nil, "unrelated server tool")
        let start = block(["type": "server_tool_use", "id": "s", "name": "web_search"])
        expect(claude.claude(start)?.phase == .searching, "Claude start")
        let error = block(["type": "web_search_tool_result", "tool_use_id": "s", "content": ["type": "web_search_tool_result_error"]])
        expect(claude.claude(error)?.phase == .failed, "Claude search error")
        let messageUsage: Object = ["type": "message_delta", "usage": ["server_tool_use": ["web_search_requests": 1]]]
        expect(claude.claude(messageUsage)?.phase == .failed, "billable failure remains a failure")
        var fallback = NativeSearchObserver()
        _ = fallback.claude(start)
        let cite: Object = ["type": "content_block_delta", "delta": ["type": "citations_delta",
            "citation": ["type": "web_search_result_location", "url": url, "title": "Test"]]]
        let receipt = fallback.claude(cite)
        expect(receipt?.sources.count == 1 && receipt?.phase == .completed, "Messages citation without result block")
        _ = fallback.claude(messageUsage)
        let stop = fallback.claude(["type": "message_stop"])
        expect(stop?.phase != .searching, "missing tool result cannot leave search active")

        var google = NativeSearchObserver()
        func googlePart(_ part: Object) -> Object { ["content": ["parts": [part]]] }
        expect(google.google(googlePart(["text": "web search", "thought": true])) == nil, "typed thought is not a call")
        expect(google.google(googlePart(["toolCall": ["toolType": "URL_CONTEXT"]])) == nil, "not search")
        let tool: Object = ["toolType": "GOOGLE_SEARCH_WEB", "id": "gg"]
        expect(google.google(googlePart(["toolCall": tool]))?.phase == .searching, "Gemini start")
        expect(google.google(googlePart(["toolResponse": tool]))?.phase == .completed, "Gemini result")
        let info: Object = ["groundingChunks": [["maps": ["uri": "xyz"]], ["web": ["uri": url, "title": "Page"]]]]
        expect(google.google(["groundingMetadata": info])?.sources.first?.isCitation == false, "unconfirmed web chunk")
        let supported = google.google(["groundingMetadata": ["groundingSupports": [["groundingChunkIndices": [1, -1, 999_999]]]]])
        expect(supported?.sources.first?.isCitation == true && supported?.sources.first?.title == "Page", "cross-frame chunk index")
        var metadataOnly = NativeSearchObserver()
        let queries: Object = ["groundingMetadata": ["webSearchQueries": ["not saved"]]]
        expect(metadataOnly.google(queries)?.phase == .completed, "late Google grounding is not a start")

        var mistral = NativeSearchObserver()
        expect(mistral.mistralExecution(name: "code_interpreter", id: "0", done: false, failed: false, results: nil) == nil, "code tool")
        expect(mistral.mistralExecution(name: "web_search_premium", id: "1", done: false, failed: false, results: nil)?.phase == .searching, "premium progress")
        let items = ["x123": ["url": url, "title": "One", "secret": "ignored"], "bad": ["url": "file:///a"]]
        let result = mistral.mistralExecution(name: "web_search_premium", id: "1", done: true, failed: false, results: items)!
        expect(result.sources.count == 1 && result.sources[0].referenceIDs == ["x123"], "safe references")
        let referenced = mistral.mistralReference(citation)!
        expect(referenced.sources.count == 1 && referenced.sources[0].isCitation, "promoted citation")
        let persisted = String(decoding: try JSONEncoder().encode(referenced), as: UTF8.self)
        expect(!persisted.contains("ignored"), "no snippets or raw tool data persisted")
        expect(mistral.mistralFinish(["connectors": ["web_search_premium": 1, "web_search": 1]])?.queryCount == 2, "query count is separate")

        for bad in ["javascript:alert(1)", "file:///tmp/x", "https://", "//host", "https://a:b@example.org", "https://example.org/\n"] {
            expect(NativeSearchSource.destination(bad) == nil, "reject unsafe URL")
        }
        var many = NativeSearchSummary()
        for i in 0..<100 {
            many.add(NativeSearchSource(["url": "https://example.org/\(i)"], cited: false)!)
        }
        many.add(NativeSearchSource(citation, cited: true)!)
        expect(many.sources.count == 64 && many.sources.last?.url == url, "bound metadata, prefer actual citations")
        print("PASS: \(checks) native search assertions")
    }
}

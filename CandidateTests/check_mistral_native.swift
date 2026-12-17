import Foundation

final class NativeFixtureProtocol: URLProtocol {
    static var root = URL(fileURLWithPath: ".")
    static var captured: [[String: Any]] = []
    static let lock = NSLock()
    static var cancelled = 0
    private var delayed: DispatchWorkItem?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { delayed?.cancel(); Self.lock.lock(); Self.cancelled += 1; Self.lock.unlock() }
    static func event(_ object: [String: Any]) -> String {
        "data: " + String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)! + "\n\n"
    }
    static let done = event(["type": "conversation.response.done", "usage": ["prompt_tokens": 8, "completion_tokens": 2, "total_tokens": 10]])
    func send(_ body: Data, mime: String = "text/event-stream", status: Int = 200, finish: Bool = true) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": mime])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        if finish { client?.urlProtocolDidFinishLoading(self) }
    }
    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: buffer.count)
                if n <= 0 { break }; data.append(contentsOf: buffer.prefix(n))
            }
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let mode = request.value(forHTTPHeaderField: "X-Fixture") ?? "plain"
        Self.lock.lock()
        Self.captured.append(["url": request.url!.absoluteString, "body": body, "mode": mode,
                              "hasAuthorization": request.value(forHTTPHeaderField: "Authorization") != nil])
        Self.lock.unlock()
        if request.url?.path == "/v1/models" {
            send(try! Data(contentsOf: Self.root.appendingPathComponent("models.json")), mime: "application/json"); return
        }
        if request.url?.host == "files.example" {
            send(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jZ9kAAAAASUVORK5CYII=")!, mime: "image/png")
            return
        }
        if request.url?.path.contains("/files/") == true {
            send(Data(#"{"url":"https://files.example/generated.png"}"#.utf8), mime: "application/json")
            return
        }
        if mode.hasPrefix("replay-") {
            let name = String(mode.dropFirst(7))
            let record = try! JSONSerialization.jsonObject(with: Data(contentsOf: Self.root.appendingPathComponent("official-\(name).json"))) as! [String: Any]
            send(Data((record["payload"] as! String).utf8)); return
        }
        if mode == "http-error" { send(Data(#"{"message":"fixture 422"}"#.utf8), mime: "application/json", status: 422); return }
        if mode == "error" { send(Data(Self.event(["type": "conversation.response.error", "code": 500, "message": "fixture interrupted"]).utf8)); return }
        let text = Self.event(["type": "message.output.delta", "output_index": 0, "content_index": 0, "content": "answer"])
        if mode == "cancel" {
            send(Data(text.utf8), finish: false)
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.client?.urlProtocol(self, didLoad: Data(Self.done.utf8))
                self.client?.urlProtocolDidFinishLoading(self)
            }
            delayed = item; DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: item); return
        }
        if mode == "truncated" { send(Data(text.utf8)); return }
        if mode == "malformed" {
            let call = Self.event(["type": "function.call.delta", "tool_call_id": "BadArgs01", "name": "double", "arguments": "{\"n\":"])
            send(Data((call + Self.done).utf8)); return
        }
        if mode == "execution-files" {
            let file: [String: Any] = ["type": "file_url", "file_url": "https://files.example/generated.png", "file_name": "chart.png", "file_type": "png"]
            send(Data((Self.event(["type": "tool.execution.done", "name": "code_interpreter", "info": ["result": [file]]]) + text + Self.done).utf8)); return
        }
        if mode == "mixed" {
            let inputs = body["inputs"] as? [[String: Any]] ?? []
            if inputs.last?["type"] as? String == "function.result" {
                send(Data((Self.event(["type": "message.output.delta", "content": "42 [qa"]) + Self.event(["type": "message.output.delta", "content": "Ref]"]) + Self.done).utf8)); return
            }
            let events: [[String: Any]] = [
                ["type": "tool.execution.started", "output_index": 0, "id": "tool_fixture", "name": "web_search", "arguments": ""],
                ["type": "tool.execution.delta", "output_index": 0, "arguments": "{\"query\":\"fixture\"}"],
                ["type": "tool.execution.done", "output_index": 0, "name": "web_search", "info": ["result": "{\"qaRef\":{\"title\":\"found\",\"url\":\"https://example.org/a\"}}"]],
                ["type": "message.output.delta", "output_index": 1, "content_index": 0, "id": "msg_fixture", "content": ["type": "thinking", "thinking": [["type": "text", "text": "think"]], "signature": "opaque"]],
                ["type": "message.output.delta", "output_index": 1, "content_index": 1, "content": ["type": "tool_reference", "title": "Source [A]", "url": "https://example.org/a"]],
                ["type": "function.call.delta", "output_index": 2, "id": "fc_fixture", "tool_call_id": "Ab12Cd34E", "name": "double", "arguments": "{\"n\":"],
                ["type": "function.call.delta", "output_index": 2, "arguments": "21}"]
            ]
            send(Data((events.map(Self.event).joined() + Self.done).utf8)); return
        }
        // Some providers omit the JSON type and identify it in the SSE event line.
        let eventNamed = "event: message.output.delta\n" + Self.event(["content": "answer"])
        send(Data(((mode == "event-name" ? eventNamed : text) + Self.done).utf8))
    }
}

@main struct NativeChecks {
    static var assertions = 0
    static var providerType: ProviderType = .openAI
    static var failures: [String] = []
    static var rows: [[String: Any]] = []
    static let function: [String: Any] = ["type": "function", "function": ["name": "double", "description": "Return twice n.", "parameters": ["type": "object", "properties": ["n": ["type": "integer"]], "required": ["n"]]]]
    static func check(_ value: Bool, _ label: String) { assertions += 1; if !value { failures.append(label) } }
    static func provider(_ mode: String, code: Bool = false, premium: Bool = false) -> ProviderConfiguration {
        .init(id: UUID(), enabled: true, name: "Custom", type: providerType, apiKey: "fixture-key", baseURL: "https://api.mistral.ai/v1", chatPath: "/chat/completions",
              models: [.init(id: "mistral-small-latest", builtInTools: code ? [.codeInterpreter] : [], mistralPremiumSearch: premium)],
              customHeaders: [.init(name: "X-Fixture", value: mode)])
    }
    static func run(_ label: String, config: ProviderConfiguration, prompt: String = "fixture", tools: Bool = false, search: Bool = true, messages: [ChatRequestMessage]? = nil) async -> [String: Any] {
        let opts = ChatRequestOptions(temperature: 0, maxTokens: 768, tools: tools ? [function] : nil, builtInSearch: search)
        let history = messages ?? [.init(role: "user", content: prompt)]
        let stream = tools ? AIChatService.streamReplyWithTools(provider: config, modelID: "mistral-small-latest", messages: history, options: opts, toolHandler: { name, args, _ in
            guard name == "double", let n = args["n"] as? Int else { return "invalid function" }
            return String(n * 2)
        }) : AIChatService.streamReply(provider: config, modelID: "mistral-small-latest", messages: history, options: opts)
        var row: [String: Any] = ["case": label]
        var search: NativeSearchSummary?
        var text = "", reasoning = "", calls = 0, images = 0, files = 0, usage = 0
        do {
            for try await event in stream {
                switch event {
                case .text(let value): text += value
                case .nativeSearch(let summary): search = summary
                case .reasoning(let value): reasoning += value
                case .toolCalls(let value): calls += value.count
                case .generatedFile(let file):
                    if (try? Data(contentsOf: file.url).count) == file.byteCount { files += 1 }
                case .generatedImage: images += 1
                case .usage: usage += 1
                default: break
                }
            }
        } catch { row["error"] = error.localizedDescription }
        row.merge(["text": text, "reasoningChars": reasoning.count, "calls": calls, "images": images, "files": files, "usageEvents": usage]) { _, new in new }
        let sources = search?.sources ?? []
        let references = sources.filter { $0.isCitation && NativeSearchSource.destination($0.url) != nil }
        row["referenceCount"] = references.count
        row["hasReference"] = !references.isEmpty || text.contains("https://")
        row["preservedTestReference"] = sources.contains {
            $0.url == "https://example.org/a" && $0.isCitation && $0.referenceIDs.contains("qaRef")
        }
        rows.append(row)
        print("\(label): \(row["error"] ?? "OK") text=\(text.prefix(100)) calls=\(calls) images=\(images)")
        return row
    }
    static func fixtures(_ root: String) async throws {
        NativeFixtureProtocol.root = URL(fileURLWithPath: root)
        URLProtocol.registerClass(NativeFixtureProtocol.self)
        let p = provider("plain")
        let catalog = try await AIChatService.fetchModels(for: p)
        let small = catalog.first { $0.id == "mistral-small-latest" }
        check(small?.supportsTools == true, "fetched official model advertises tools without a manual override")
        check(small?.capabilities.input.contains(.image) == true, "fetched official vision capability")
        check(small?.capabilities.abilities.contains(.reasoning) == true, "fetched official reasoning capability")
        let opts = ChatRequestOptions(systemPrompt: "system fixture", temperature: 0.2, maxTokens: 321, tools: [function], builtInSearch: true)
        for base in ["https://openrouter.ai/api/v1", "https://api.openai.com/v1", "https://api.mistral.ai.example/v1", "https://example.org/mistral/v1"] {
            var other = p; other.baseURL = base; other.type = .openAI
            check(!MistralRequestPolicy.usesConversations(provider: other, modelID: "mistral-small-latest", options: opts), "no native route for \(base)")
        }
        check(!MistralRequestPolicy.usesConversations(provider: p, modelID: "mistral-small-latest", options: .init()), "disabled search keeps chat route")
        check(MistralRequestPolicy.usesConversations(provider: provider("plain", code: true), modelID: "mistral-small-latest", options: .init()), "code-only selects native route")
        let body = MistralRequestPolicy.body(provider: provider("plain", premium: true), modelID: "mistral-small-latest", messages: [.init(role: "system", content: "extra system"), .init(role: "user", content: "fixture")], options: opts, custom: ["stream_options": ["include_usage": true], "max_output_tokens": 222, "completion_args": ["temperature": 0.7]])
        check(body["messages"] == nil && body["stream_options"] == nil && body["max_output_tokens"] == nil, "native schema strips foreign fields")
        check(body["store"] as? Bool == false && body["stream"] as? Bool == true, "local history and streaming defaults")
        check((body["completion_args"] as? [String: Any])?["temperature"] as? Double == 0.7, "nested custom completion wins")
        check(body["instructions"] as? String == "system fixture\n\nextra system", "system instructions preserved")
        check((body["tools"] as? [[String: Any]])?.contains { $0["type"] as? String == "web_search_premium" } == true, "premium selected only on enabled search")
        let legacy = try JSONDecoder().decode(ModelConfiguration.self, from: Data(#"{"id":"mistral-small-latest","displayName":"Old"}"#.utf8))
        check(!legacy.mistralPremiumSearch, "old settings decode with search upgrade off")
        for name in ["search", "premium", "code", "files"] {
            let row = await run("replay-\(name)", config: provider("replay-\(name)", code: name == "code" || name == "files"))
            check(row["error"] == nil && !(row["text"] as? String ?? "").isEmpty, "real \(name) SSE parses")
            check(row["usageEvents"] as? Int == 1, "\(name) usage")
            if name == "search" || name == "premium" {
                check((row["referenceCount"] as? Int ?? 0) > 0, "\(name) has structured web citations")
                check((row["text"] as? String)?.contains("](<https://") == false, "\(name) generated titles kept out of text")
            }
            if name == "files" { check(row["images"] as? Int == 1, "generated image delivered once") }
        }
        check(NativeFixtureProtocol.captured.filter { ($0["url"] as? String)?.hasPrefix("https://files.example") == true }.allSatisfy { $0["hasAuthorization"] as? Bool == false }, "signed file download has no API key")
        let mixed = await run("mixed", config: provider("mixed"), tools: true)
        check(mixed["error"] == nil && mixed["calls"] as? Int == 1 && (mixed["text"] as? String)?.contains("42") == true, "server search plus app function round trip")
        check(mixed["text"] as? String == "42 [qaRef]" && mixed["preservedTestReference"] as? Bool == true, "fragmented source IDs resolve across local tool rounds")
        check(mixed["reasoningChars"] as? Int == 5, "thinking content preserved once")
        let replay = NativeFixtureProtocol.captured.last?["body"] as? [String: Any] ?? [:]
        let inputs = replay["inputs"] as? [[String: Any]] ?? []
        check(inputs.map { $0["type"] as? String ?? "" } == ["message.input", "message.input", "message.output", "function.call", "function.result"], "provider entries replay in order")
        check((inputs[1]["content"] as? String)?.contains("found") == true, "server result preserved during input normalization")
        check(inputs.last?["tool_call_id"] as? String == "Ab12Cd34E" && inputs.last?["result"] as? String == "42", "function ID and result preserved")
        check(inputs.allSatisfy { $0["id"] == nil && $0["created_at"] == nil }, "client replay omits server-owned entry identity")
        let file = await run("execution-files", config: provider("execution-files", code: true))
        check(file["error"] == nil && file["images"] as? Int == 1, "execution artifact works without tool_file output")
        for mode in ["http-error", "error", "truncated", "malformed"] {
            let row = await run(mode, config: provider(mode), tools: mode == "malformed")
            check(row["error"] != nil, "\(mode) reports failure")
            check(row["calls"] as? Int == 0, "\(mode) never executes incomplete function")
        }
        let named = await run("event-name", config: provider("event-name"))
        check(named["text"] as? String == "answer", "SSE event name fallback")
        let cancellation = Task {
            var count = 0
            for try await event in AIChatService.streamReply(provider: provider("cancel"), modelID: "mistral-small-latest", messages: [.init(role: "user", content: "cancel")], options: .init(builtInSearch: true)) {
                if case .text = event { count += 1 }
            }
            return count
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        cancellation.cancel()
        let value = try await cancellation.value
        check(value == 1, "cancel after first chunk without extra output")
        URLProtocol.unregisterClass(NativeFixtureProtocol.self)
    }
    static func live(_ keyFile: String) async throws {
        let key = try String(contentsOfFile: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        func liveProvider(code: Bool = false, premium: Bool = false) -> ProviderConfiguration {
            var config = provider("live", code: code, premium: premium)
            config.apiKey = key; config.customHeaders = []
            if let base = ProcessInfo.processInfo.environment["MOCCA_MISTRAL_TEST_BASE_URL"] { config.baseURL = base }
            return config
        }
        if CommandLine.arguments.contains("recorded-tools") {
            let premiumOnly = CommandLine.arguments.contains("premium-only")
            for premium in premiumOnly ? [true] : [false, true] {
                let row = await run(premium ? "recorded-premium" : "recorded-search", config: liveProvider(premium: premium), prompt: premium ? "Search the web for one science news article published this week. Use your available search tool and return the article title and its source URL in one sentence." : "Search the web for Python's official downloads page. Reply with its URL and a citation.")
                check(row["error"] == nil && row["hasReference"] as? Bool == true, "recorded search result premium=\(premium)")
            }
            if premiumOnly { return }
            let file = await run("recorded-code-files", config: liveProvider(code: true), prompt: "Use code_interpreter to calculate 17*23 and create a 16 by 16 solid red PNG with Pillow and a tiny CSV containing x,y and 1,2. Return both files for download and the numeric result in one sentence.", search: false)
            check(file["error"] == nil && file["images"] as? Int == 1 && (file["text"] as? String)?.contains("391") == true && file["files"] as? Int == 1, "recorded Python artifacts")
            return
        }
        if CommandLine.arguments.contains("type-smoke") {
            var config = liveProvider()
            config.models = try await AIChatService.fetchModels(for: config)
            let model = config.models.first { $0.id == "mistral-small-latest" }
            check(model?.supportsTools == true, "explicit Mistral catalog advertises tools")
            let chat = await run("explicit-chat", config: config, prompt: "Reply exactly MOCCA_OK.", search: false)
            check(chat["error"] == nil && (chat["text"] as? String)?.contains("MOCCA_OK") == true, "explicit chat")
            let tool = await run("explicit-function", config: config, prompt: "Call double with n=21 once, then answer with the result.", tools: true, search: false)
            check(tool["error"] == nil && tool["calls"] as? Int == 1 && (tool["text"] as? String)?.contains("42") == true, "explicit app function continuation")
            for premium in [false, true] {
                let row = await run(premium ? "explicit-premium-search" : "explicit-search", config: liveProvider(premium: premium), prompt: premium ? "Use web_search_premium to find one recent science news article. Reply with its title and source URL in one sentence." : "Use web_search to find Python's official downloads page. Reply with its URL and a citation.")
                check(row["error"] == nil && row["hasReference"] as? Bool == true, "explicit search citation premium=\(premium)")
            }
            let code = await run("explicit-code", config: liveProvider(code: true), prompt: "Use code_interpreter to calculate 17*23. Reply only with the result.", search: false)
            check(code["error"] == nil && (code["text"] as? String)?.contains("391") == true, "explicit code-only")
            let mixed = await run("explicit-code-with-function", config: liveProvider(code: true), prompt: "Use code_interpreter to calculate 17*23 and call double with n=21. Use both tools, then give only their two numeric results.", tools: true, search: false)
            check(mixed["error"] == nil && mixed["calls"] as? Int == 1 && (mixed["text"] as? String)?.contains("42") == true && (mixed["text"] as? String)?.contains("391") == true, "explicit server and app tool continuation")
            var old = config; old.type = .openAI
            let legacy = await run("legacy-openai-type-chat", config: old, prompt: "Reply exactly MOCCA_OK.", search: false)
            check(legacy["error"] == nil && (legacy["text"] as? String)?.contains("MOCCA_OK") == true, "legacy configuration still works")
            return
        }
        if CommandLine.arguments.contains("catalog-only") {
            var config = liveProvider()
            config.models = try await AIChatService.fetchModels(for: config)
            let model = config.models.first { $0.id == "mistral-small-latest" }
            check(model?.supportsTools == true && model?.capabilities.input.contains(.image) == true && model?.capabilities.abilities.contains(.reasoning) == true, "live official catalog capabilities")
            let tool = await run("official-fetched-model-tool", config: config, prompt: "Call double with n=21 once, then answer with the result.", tools: true, search: false)
            check(tool["error"] == nil && tool["calls"] as? Int == 1 && (tool["text"] as? String)?.contains("42") == true, "fetched model function roundtrip")
            let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments.last!))
            let vision = await run("official-fetched-model-image", config: config, search: false, messages: [.init(role: "user", content: "What color fills this image? Reply with one English color word.", images: [.init(mimeType: "image/png", base64Data: data.base64EncodedString())])])
            check(vision["error"] == nil && (vision["text"] as? String)?.lowercased().contains("red") == true, "official vision request after catalog import")
            return
        }
        if CommandLine.arguments.contains("files-only") {
            let files = await run("official-generated-files", config: liveProvider(code: true), prompt: "Use code_interpreter to create a 16 by 16 solid red PNG with Pillow and a tiny CSV containing x,y and 1,2. Return both generated files for download, with one short sentence.", search: false)
            check(files["error"] == nil && files["images"] as? Int == 1 && files["files"] as? Int == 1, "official files downloaded")
            return
        }
        if CommandLine.arguments.contains("mixed-only") {
            for code in [false, true] {
                let row = await run(code ? "official-code-with-function" : "official-search-with-function", config: liveProvider(code: code), prompt: code
                    ? "First use code_interpreter to calculate 17*23, then call double with n=21 exactly once. Return both numbers."
                    : "First use web_search to find Python's official downloads page. Then call double with n=21 exactly once. Reply with the number and cite the page.", tools: true, search: !code)
                check(row["error"] == nil && row["calls"] as? Int == 1 && (row["text"] as? String)?.contains("42") == true, "official mixed roundtrip code=\(code)")
                check(code ? (row["text"] as? String)?.contains("391") == true : row["hasReference"] as? Bool == true, "server tool result retained code=\(code)")
            }
            let files = await run("official-generated-files", config: liveProvider(code: true), prompt: "Use code_interpreter with Pillow to create a 16x16 solid red PNG image and a tiny CSV containing x,y and 1,2. Return both files.", search: false)
            check(files["error"] == nil && files["images"] as? Int == 1 && files["files"] as? Int == 1, "official files downloaded")
            return
        }
        let chat = await run("official-chat", config: liveProvider(), prompt: "Reply with exactly MOCCA_OK.", search: false)
        check(chat["error"] == nil && (chat["text"] as? String)?.contains("MOCCA_OK") == true, "official native chat")
        let tool = await run("official-chat-function", config: liveProvider(), prompt: "Call double with n=21 once; answer with the result.", tools: true, search: false)
        check(tool["error"] == nil && tool["calls"] as? Int == 1 && (tool["text"] as? String)?.contains("42") == true, "official chat function roundtrip")
        for premium in [false, true] {
            let row = await run(premium ? "official-premium-search" : "official-search", config: liveProvider(premium: premium), prompt: premium ? "Use web_search_premium once to find one science news article. Reply in one short sentence citing its source." : "Use web_search once to find the official Python downloads page. Reply in one short sentence citing the source.")
            check(row["error"] == nil && row["hasReference"] as? Bool == true, "official search citation premium=\(premium)")
        }
        let code = await run("official-code", config: liveProvider(code: true), prompt: "Use code_interpreter to calculate 17*23. Return just the number.", search: false)
        check(code["error"] == nil && (code["text"] as? String)?.contains("391") == true, "official code result")
        let mixed = await run("official-search-with-function", config: liveProvider(), prompt: "First use web_search to find Python's official downloads page. Then call double with n=21 once. Reply with the number and a citation for the page.", tools: true)
        check(mixed["error"] == nil && mixed["calls"] as? Int == 1 && (mixed["text"] as? String)?.contains("42") == true && mixed["hasReference"] as? Bool == true, "official mixed search/function replay")
        let followup = await run("official-history", config: liveProvider(), prompt: "", messages: [.init(role: "user", content: "Remember the synthetic token MOCCA_8451."), .init(role: "assistant", content: "Remembered MOCCA_8451."), .init(role: "user", content: "What was the token? Reply with only that token; no search needed.")])
        check(followup["error"] == nil && (followup["text"] as? String)?.contains("MOCCA_8451") == true, "local multi-turn history")
    }
    static func main() async throws {
        if CommandLine.arguments.contains("mistral-type") { providerType = .mistral }
        if CommandLine.arguments[2] == "live" { try await live(CommandLine.arguments[3]) }
        else { try await fixtures(CommandLine.arguments[3]) }
        var report: [String: Any] = ["status": failures.isEmpty ? "PASS" : "FAIL", "assertions": assertions, "failures": failures, "cases": rows]
        if CommandLine.arguments[2] != "live" { report["requests"] = NativeFixtureProtocol.captured }
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
        print("\(failures.isEmpty ? "PASS" : "FAIL"): \(assertions) assertions, \(failures)")
        if !failures.isEmpty { exit(1) }
    }
}

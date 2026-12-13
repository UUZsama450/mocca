import Foundation

final class FixtureURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var captured: [[String: Any]] = []
    static var wireFailures: [String] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
            stream.close()
        }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let scenario = request.value(forHTTPHeaderField: "X-Fixture") ?? "plain"
        Self.lock.lock()
        Self.captured.append(["url": request.url!.absoluteString, "scenario": scenario, "body": body])
        Self.lock.unlock()
        func verify(_ value: Bool, _ label: String) {
            guard !value else { return }
            Self.lock.lock(); Self.wireFailures.append(label); Self.lock.unlock()
        }
        let native = request.url?.host?.lowercased() == "api.mistral.ai"
            && !(request.url?.path.contains("/openai/") ?? false)
        if native && scenario != "custom-override" {
            verify(body["stream_options"] == nil, "native Mistral omits stream_options: \(scenario)")
        }
        if scenario == "http-error" {
            send(status: 422, content: Data(#"{"error":{"message":"fixture rejected parameter"}}"#.utf8))
            return
        }
        func delta(_ value: [String: Any], finish: String? = nil) -> [String: Any] {
            var choice: [String: Any] = ["delta": value]
            if let finish { choice["finish_reason"] = finish }
            return ["choices": [choice]]
        }
        let think: [String: Any] = ["type": "thinking", "thinking": [["type": "text", "text": "calculate "]], "signature": "opaque-fixture-signature"]
        var events: [[String: Any]]
        switch scenario {
        case "typed", "typed-tools", "typed-snapshot", "typed-duplicate":
            var content: [String: Any] = ["content": [think, ["type": "text", "text": "answer"], ["type": "unknown", "text": "DO NOT DISPLAY"]]]
            if scenario == "typed-duplicate" { content["reasoning"] = "calculate " }
            events = scenario == "typed-snapshot" ? [["choices": [["message": content]]]] : [delta(content)]
        case "tool-round", "parallel-tools", "missing-id":
            let messages = body["messages"] as? [[String: Any]] ?? []
            if let tool = messages.last, tool["role"] as? String == "tool" {
                let assistant = messages.first { $0["tool_calls"] != nil } ?? [:]
                let calls = assistant["tool_calls"] as? [[String: Any]] ?? []
                if scenario == "missing-id" {
                    let id = tool["tool_call_id"] as? String ?? ""
                    verify(id.range(of: "^[A-Za-z0-9]{9}$", options: .regularExpression) != nil, "native missing ID has valid fallback")
                } else {
                    verify(calls.first?["id"] as? String == "Ab12Cd34E", "preserve upstream tool ID")
                }
                verify(calls.last?["id"] as? String == tool["tool_call_id"] as? String, "tool result ID matches replayed call")
                verify(tool["content"] as? String == "42", "fragmented tool arguments reach the handler intact")
                if native, scenario == "tool-round" {
                    let blocks = assistant["content"] as? [[String: Any]] ?? []
                    verify(blocks.first?["signature"] as? String == "opaque-fixture-signature", "native typed reasoning/signature replayed")
                    verify(assistant["reasoning"] == nil && assistant["reasoning_details"] == nil, "no foreign reasoning fields on Mistral")
                } else if !native, scenario == "tool-round" {
                    let details = assistant["reasoning_details"] as? [[String: Any]] ?? []
                    verify(details.last?["data"] as? String == "opaque-router-state", "OpenRouter reasoning replay retained")
                }
                events = [delta(["content": "42"], finish: "stop")]
            } else if scenario == "parallel-tools" {
                events = [delta(["tool_calls": [
                    ["id": "Ab12Cd34E", "type": "function", "function": ["name": "double", "arguments": "{\"n\":21}"]],
                    ["id": "Fg56Hi78J", "type": "function", "function": ["name": "double", "arguments": "{\"n\":21}"]]
                ]], finish: "tool_calls")]
            } else {
                var call: [String: Any] = ["index": 0, "type": "function", "function": ["name": "double", "arguments": "{\"n\":"]]
                if scenario != "missing-id" { call["id"] = "Ab12Cd34E" }
                var tail: [String: Any] = ["index": 0, "function": ["arguments": "21}"]]
                if scenario != "missing-id" { tail["id"] = "Ab12Cd34E" }
                var first: [String: Any] = ["content": native ? [think] : "", "tool_calls": [call]]
                if !native {
                    first["reasoning_details"] = [["type": "reasoning.text", "text": "calculate "], ["type": "reasoning.encrypted", "data": "opaque-router-state"]]
                }
                events = [delta(first), delta(["tool_calls": [tail]], finish: "tool_calls")]
            }
        case "responses":
            verify(body["input"] != nil && body["messages"] == nil, "Responses request schema retained")
            events = [["type": "response.output_text.delta", "delta": "answer"], ["type": "response.completed", "response": ["usage": ["input_tokens": 8, "output_tokens": 2]]]]
        case "claude":
            verify(request.value(forHTTPHeaderField: "x-api-key") == "synthetic-key", "Claude authentication retained")
            events = [["type": "content_block_delta", "delta": ["type": "thinking_delta", "thinking": "calculate "]], ["type": "content_block_delta", "delta": ["type": "text_delta", "text": "answer"]]]
        case "gemini":
            verify(body["contents"] != nil, "Gemini request schema retained")
            events = [["candidates": [["content": ["parts": [["thought": true, "text": "calculate "], ["text": "answer"]]]]]]]
        case "router-reasoning":
            events = [delta(["reasoning": "calculate ", "reasoning_details": [["type": "reasoning.text", "text": "calculate "]], "content": "answer"])]
        case "image", "image-mixed", "image-error":
            let pixel = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jZ9kAAAAASUVORK5CYII="
            let encoded = scenario == "image-error" ? "???" : pixel
            let value: [String: Any] = ["content": scenario == "image-mixed" ? "answer" : "", "images": [["image_url": ["url": "data:image/png;base64," + encoded]]]]
            // Repeated image payloads must not create a second attachment.
            events = [delta(value), delta(["images": value["images"]!])]
        default:
            events = [delta(["content": "answer"], finish: "stop")]
        }
        events.append(["choices": [], "usage": ["prompt_tokens": 8, "completion_tokens": 2, "total_tokens": 10]])
        let payload = events.map { "data: " + String(data: try! JSONSerialization.data(withJSONObject: $0), encoding: .utf8)! + "\n\n" }.joined() + "data: [DONE]\n\n"
        send(status: 200, content: Data(payload.utf8))
    }

    private func send(status: Int, content: Data) {
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": status == 200 ? "text/event-stream" : "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: content)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main struct CompatibilityChecks {
    static var assertions = 0
    static var failures: [String] = []
    static var results: [[String: Any]] = []
    static let tool: [String: Any] = ["type": "function", "function": ["name": "double", "description": "Return twice n. Call exactly once when asked.", "parameters": ["type": "object", "properties": ["n": ["type": "integer"]], "required": ["n"]]]]

    static func check(_ value: Bool, _ label: String) {
        assertions += 1
        if !value { failures.append(label) }
    }

    static func provider(_ base: String, scenario: String, type: ProviderType = .openAI, router: Bool = false, responses: Bool = false) -> ProviderConfiguration {
        .init(id: UUID(), enabled: true, name: "Custom Provider", type: type, apiKey: "synthetic-key", baseURL: base, chatPath: "/chat/completions", models: [], brandIcon: router ? .openRouter : nil, customHeaders: [.init(name: "X-Fixture", value: scenario)], useResponsesAPI: responses)
    }

    static func run(_ label: String, provider: ProviderConfiguration, model: String = "fixture", tools: Bool = false, prompt: String = "Call double with n=21 exactly once; answer with the returned number.", options: ChatRequestOptions = .init(), messages: [ChatRequestMessage]? = nil) async -> [String: Any] {
        var opts = options
        if tools { opts.tools = [tool] }
        let inputs = messages ?? [.init(role: "user", content: prompt)]
        let stream = tools ? AIChatService.streamReplyWithTools(provider: provider, modelID: model, messages: inputs, options: opts, toolHandler: { name, args, _ in
            guard name == "double", let n = args["n"] as? Int else { return "invalid arguments" }
            return String(n * 2)
        }) : AIChatService.streamReply(provider: provider, modelID: model, messages: inputs, options: opts)
        var text = "", reasoning = "", calls = 0, usage = 0, images = 0
        var row: [String: Any] = ["label": label, "model": model]
        do {
            for try await event in stream {
                switch event {
                case .text(let value): text += value
                case .reasoning(let value): reasoning += value
                case .toolCalls(let values): calls += values.count
                case .usage: usage += 1
                case .generatedImage: images += 1
                default: break
                }
            }
        } catch { row["error"] = error.localizedDescription }
        row["text"] = text; row["reasoning_chars"] = reasoning.count
        row["tool_calls"] = calls; row["usage_events"] = usage
        row["images"] = images
        results.append(row)
        print("\(label): \(row["error"] == nil ? "received" : "ERROR") text=\(text.prefix(90)) tools=\(calls) reasoning_chars=\(reasoning.count)")
        return row
    }

    static func fixtures() async {
        URLProtocol.registerClass(FixtureURLProtocol.self)
        let mistral = "https://api.mistral.ai/v1"
        for scenario in ["plain", "typed", "typed-snapshot", "typed-duplicate"] {
            for tools in [false, true] {
                let row = await run("native/\(scenario)/tools=\(tools)", provider: provider(mistral, scenario: scenario), tools: tools)
                check(row["error"] == nil && row["text"] as? String == "answer", "native answer \(scenario) tools=\(tools)")
                if scenario != "plain" { check(row["reasoning_chars"] as? Int == 10, "typed reasoning once \(scenario) tools=\(tools)") }
                check(row["usage_events"] as? Int == 1, "native usage retained")
            }
        }
        for scenario in ["tool-round", "parallel-tools", "missing-id"] {
            let row = await run("native/\(scenario)", provider: provider(mistral, scenario: scenario), tools: true)
            check(row["text"] as? String == "42", "native tool round finishes")
            check(row["tool_calls"] as? Int == (scenario == "parallel-tools" ? 2 : 1), "all native tool calls received")
        }
        for scenario in ["plain", "typed", "typed-snapshot", "typed-duplicate", "tool-round", "parallel-tools", "missing-id"] {
            for tools in [false, true] where tools || !["tool-round", "parallel-tools", "missing-id"].contains(scenario) {
                let row = await run("explicit-mistral/\(scenario)/tools=\(tools)", provider: provider(mistral, scenario: scenario, type: .mistral, responses: true), tools: tools)
                let expected = ["tool-round", "parallel-tools", "missing-id"].contains(scenario) ? "42" : "answer"
                check(row["error"] == nil && row["text"] as? String == expected, "explicit type chat/tool result \(scenario)")
                let request = FixtureURLProtocol.captured.last ?? [:]
                let body = request["body"] as? [String: Any] ?? [:]
                check(body["messages"] != nil && body["stream_options"] == nil, "explicit type uses native chat schema despite stale Responses setting")
            }
        }
        for (base, router, expected) in [
            ("https://api.openai.com/v1", false, true),
            ("https://openrouter.ai/api/v1", true, false),
            ("https://proxy.example/v1", false, true),
            ("https://api.mistral.ai.proxy.example/v1", false, true),
            ("https://proxy.example/mistral.ai/v1", false, true),
            ("https://api.mistral.ai/openai/v1", false, true),
            ("  https://API.MISTRAL.AI/v1  ", false, false)
        ] {
            for tools in [false, true] {
                let row = await run("host/\(base)/tools=\(tools)", provider: provider(base, scenario: "plain", router: router), model: "mistralai/fixture", tools: tools)
                check(row["text"] as? String == "answer", "existing host answer \(base)")
                let body = FixtureURLProtocol.captured.last?["body"] as? [String: Any] ?? [:]
                check((body["stream_options"] != nil) == expected, "host-only usage rule \(base)")
            }
        }
        for scenario in ["tool-round", "parallel-tools"] {
            let row = await run("router/\(scenario)", provider: provider("https://openrouter.ai/api/v1", scenario: scenario, router: true), tools: true)
            check(row["text"] as? String == "42", "OpenRouter tool round preserved")
        }
        for (scenario, config) in [
            ("router-reasoning", provider("https://openrouter.ai/api/v1", scenario: "router-reasoning", router: true)),
            ("responses", provider("https://api.openai.com/v1", scenario: "responses", responses: true)),
            ("claude", provider("https://api.anthropic.com/v1", scenario: "claude", type: .claude)),
            ("gemini", provider("https://generativelanguage.googleapis.com/v1beta", scenario: "gemini", type: .google))
        ] {
            for tools in [false, true] {
                let row = await run("regression/\(scenario)/tools=\(tools)", provider: config, tools: tools)
                check(row["text"] as? String == "answer", "\(scenario) answer preserved")
                if scenario != "responses" { check(row["reasoning_chars"] as? Int == 10, "\(scenario) reasoning preserved once") }
            }
        }
        let error = await run("http-error", provider: provider(mistral, scenario: "http-error"))
        check((error["error"] as? String)?.contains("422") == true, "HTTP validation error surfaced")
        for scenario in ["image", "image-mixed", "image-error"] {
            for tools in [false, true] {
                let row = await run("image/\(scenario)/tools=\(tools)", provider: provider("https://openrouter.ai/api/v1", scenario: scenario, router: true), tools: tools)
                if scenario == "image-error" {
                    check(row["error"] != nil && row["images"] as? Int == 0, "invalid image rejected")
                } else {
                    check(row["error"] == nil && row["images"] as? Int == 1, "image bytes decoded once")
                    if scenario == "image-mixed" { check(row["text"] as? String == "answer", "mixed image/text preserved") }
                }
            }
        }
        let image = ChatRequestImage(mimeType: "image/png", base64Data: "fixture-base64")
        _ = await run("native/image-input", provider: provider(mistral, scenario: "plain"), messages: [.init(role: "user", content: "look", images: [image])])
        let body = FixtureURLProtocol.captured.last?["body"] as? [String: Any] ?? [:]
        let messages = body["messages"] as? [[String: Any]] ?? []
        let parts = messages.first?["content"] as? [[String: Any]] ?? []
        check((parts.last?["image_url"] as? [String: Any])?["url"] as? String == "data:image/png;base64,fixture-base64", "image input preserved")
        var custom = provider(mistral, scenario: "custom-override")
        custom.customBody = [.init(name: "reasoning_effort", value: "high"), .init(name: "stream_options", value: "{\"include_usage\":false}")]
        _ = await run("native/custom-override", provider: custom)
        let customBody = FixtureURLProtocol.captured.last?["body"] as? [String: Any] ?? [:]
        check(customBody["reasoning_effort"] as? String == "high", "explicit reasoning effort retained")
        check((customBody["stream_options"] as? [String: Any])?["include_usage"] as? Bool == false, "explicit custom body wins over defaults")
        failures.append(contentsOf: FixtureURLProtocol.wireFailures)
    }

    static func live(keyFile: String, base: String) async throws {
        let key = try String(contentsOfFile: keyFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        var config = provider(base, scenario: "live", router: true)
        config.apiKey = key
        config.customHeaders = []
        config.customBody = [.init(name: "reasoning", value: "{\"enabled\":false}")]
        if CommandLine.arguments.count > 4 {
            let model = CommandLine.arguments[4]
            let tools = CommandLine.arguments[5] == "tools"
            // Some Gemini endpoints require reasoning. Exercise the normal
            // app default instead of injecting an unsupported test override.
            if model.hasPrefix("google/") { config.customBody = [] }
            let row = await run("live/\(tools ? "tool" : "chat")/\(model)", provider: config, model: model, tools: tools,
                                prompt: tools ? "Call double with n=21 exactly once; answer with the returned number." : "Reply with exactly MOCCA_OK and nothing else.", options: .init(maxTokens: model.hasPrefix("google/") ? 512 : 256))
            check(row["error"] == nil && (row["text"] as? String)?.contains(tools ? "42" : "MOCCA_OK") == true, "live \(model)")
            if tools { check(row["tool_calls"] as? Int == 1, "live tool continuation \(model)") }
            return
        }
        let models = ["mistralai/mistral-small-2603", "openai/gpt-4.1-mini", "google/gemini-3.8-flash", "anthropic/claude-haiku-4.5"]
        for model in models {
            var modelConfig = config
            if model.hasPrefix("google/") { modelConfig.customBody = [] }
            let row = await run("live/chat/\(model)", provider: modelConfig, model: model, prompt: "Reply with exactly MOCCA_OK and nothing else.", options: .init(maxTokens: model.hasPrefix("google/") ? 512 : 128))
            check(row["error"] == nil && (row["text"] as? String)?.contains("MOCCA_OK") == true, "live chat \(model)")
        }
        for model in models {
            var toolConfig = config
            if model.hasPrefix("google/") { toolConfig.customBody = [] }
            let row = await run("live/tool/\(model)", provider: toolConfig, model: model, tools: true, options: .init(maxTokens: model.hasPrefix("google/") ? 512 : 256))
            check(row["error"] == nil && row["tool_calls"] as? Int == 1 && (row["text"] as? String)?.contains("42") == true, "live tool continuation \(model)")
        }
        config.customBody = [.init(name: "reasoning", value: "{\"enabled\":true,\"effort\":\"high\"}")]
        let row = await run("live/reasoning/mistral", provider: config, model: models[0], prompt: "Compute 17 times 23. Think briefly, then answer with just the number.", options: .init(maxTokens: 512))
        check(row["error"] == nil && (row["text"] as? String)?.contains("391") == true, "live Mistral reasoning answer")
        check((row["reasoning_chars"] as? Int ?? 0) > 0, "live Mistral reasoning received")
    }

    static func main() async throws {
        if CommandLine.arguments.count > 2 {
            try await live(keyFile: CommandLine.arguments[2], base: CommandLine.arguments[3])
        } else {
            await fixtures()
        }
        var report: [String: Any] = ["assertions": assertions, "failures": failures, "cases": results, "status": failures.isEmpty ? "PASS" : "FAIL"]
        if CommandLine.arguments.count == 2 { report["requests"] = FixtureURLProtocol.captured }
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
        print("\(failures.isEmpty ? "PASS" : "FAIL"): \(assertions) assertions, \(failures.count) failures")
        for failure in failures { print("FAIL: \(failure)") }
        if !failures.isEmpty { exit(1) }
    }
}

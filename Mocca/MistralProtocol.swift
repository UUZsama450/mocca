import Foundation

enum MistralRequestPolicy {
    static func isOfficial(_ provider: ProviderConfiguration) -> Bool {
        (provider.type == .openAI || provider.type == .mistral)
            && URL(string: provider.baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() == "api.mistral.ai"
    }

    /// Explicit Mistral configurations select the native protocol. Keep the
    /// official-host fallback for configurations saved before this type existed.
    static func supportsNativeAPI(_ provider: ProviderConfiguration) -> Bool {
        provider.type == .mistral || isOfficial(provider)
    }

    static func conversationsBaseURL(_ provider: ProviderConfiguration) -> String {
        // Legacy configurations retain the exact official endpoints used in 5400.
        provider.type == .mistral ? provider.baseURL : "https://api.mistral.ai/v1"
    }

    static func usesNativeChat(_ provider: ProviderConfiguration) -> Bool {
        provider.type == .mistral || (isOfficial(provider)
            && !(URL(string: provider.baseURL)?.path.split(separator: "/").contains("openai") ?? false)
        )
    }

    static func usesConversations(provider: ProviderConfiguration, modelID: String, options: ChatRequestOptions) -> Bool {
        guard supportsNativeAPI(provider) else { return false }
        let builtIns = provider.models.first { $0.id == modelID }?.builtInTools ?? []
        return options.builtInSearch || builtIns.contains(.codeInterpreter)
    }

    static func inputs(_ messages: [ChatRequestMessage]) -> [[String: Any]] {
        messages.flatMap { message -> [[String: Any]] in
            if let entries = message.mistralEntries, !entries.isEmpty {
                // Starting a stateless continuation cannot reuse server-owned
                // entry IDs. Keep tool_call_id, which links calls and results.
                return entries.map { entry in
                    if entry["type"] as? String == "tool.execution" {
                        // Streaming executions omit identifiers required when
                        // replayed as ToolExecutionEntry. Preserve their full
                        // results as assistant context for the local tool round.
                        let info = entry["info"] as? [String: Any] ?? [:]
                        let data = try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys])
                        let result = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                        return ["type": "message.input", "role": "assistant",
                                "content": "Previously executed provider tool \(entry["name"] as? String ?? "tool") returned:\n\(result)"]
                    }
                    var input = entry
                    input.removeValue(forKey: "id")
                    input.removeValue(forKey: "created_at")
                    if let parts = input["content"] as? [[String: Any]] {
                        input["content"] = parts.map(replayContent)
                    }
                    return input
                }
            }
            if message.role == "tool", let id = message.toolCallID {
                return [["type": "function.result", "tool_call_id": id, "result": message.content]]
            }
            guard ["user", "assistant"].contains(message.role) else { return [] }
            var entries: [[String: Any]] = []
            if !message.content.isEmpty || !message.images.isEmpty || message.toolCallsJSON?.isEmpty != false {
                let content: Any
                if !message.images.isEmpty {
                    var parts: [[String: Any]] = message.content.isEmpty ? [] : [["type": "text", "text": message.content]]
                    parts += message.images.map { ["type": "image_url", "image_url": "data:\($0.mimeType);base64,\($0.base64Data)"] }
                    content = parts
                } else { content = message.content }
                entries.append(["type": "message.input", "role": message.role, "content": content])
            }
            for call in message.toolCallsJSON ?? [] {
                guard let id = call["id"] as? String,
                      let function = call["function"] as? [String: Any],
                      let name = function["name"] as? String else { continue }
                entries.append(["type": "function.call", "tool_call_id": id,
                                "name": name, "arguments": function["arguments"] ?? "{}"])
            }
            return entries
        }
    }

    private static func replayContent(_ part: [String: Any]) -> [String: Any] {
        if part["type"] as? String == "tool_reference" {
            // Citation deltas can omit ref_id, although native input validation
            // requires it. Replay the visible source instead of inventing IDs.
            var citations = NativeSearchCitations()
            return ["type": "text", "text": citations.annotations([part]) ?? (part["title"] as? String ?? "")]
        }
        if part["type"] as? String == "thinking", let thinking = part["thinking"] as? [[String: Any]] {
            var value = part
            value["thinking"] = thinking.map(replayContent)
            return value
        }
        return part
    }

    static func body(provider: ProviderConfiguration, modelID: String, messages: [ChatRequestMessage],
                     options: ChatRequestOptions, custom: [String: Any]) -> [String: Any] {
        var body = custom
        body["model"] = custom["model"] ?? modelID
        body["inputs"] = custom["inputs"] ?? inputs(messages)
        body["stream"] = true
        body["store"] = custom["store"] ?? false
        let system = ([options.systemPrompt].compactMap { $0 } + messages.filter { $0.role == "system" }.map(\.content))
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
        if body["instructions"] == nil, !system.isEmpty { body["instructions"] = system }
        var completion: [String: Any] = [:]
        if let value = options.temperature { completion["temperature"] = value }
        if let value = options.topP { completion["top_p"] = value }
        if let value = options.maxTokens { completion["max_tokens"] = value }
        for field in ["temperature", "top_p", "max_tokens", "frequency_penalty", "presence_penalty", "random_seed", "prediction", "response_format", "tool_choice", "stop", "reasoning_effort"] {
            if let value = body.removeValue(forKey: field) { completion[field] = value }
        }
        if let value = body.removeValue(forKey: "max_output_tokens"), completion["max_tokens"] == nil { completion["max_tokens"] = value }
        if let overrides = custom["completion_args"] as? [String: Any] { completion.merge(overrides) { _, new in new } }
        if !completion.isEmpty { body["completion_args"] = completion }
        for field in ["messages", "input", "stream_options"] { body.removeValue(forKey: field) }

        var tools = custom["tools"] as? [[String: Any]] ?? options.tools ?? []
        let builtIns = provider.models.first { $0.id == modelID }?.builtInTools ?? []
        if options.builtInSearch, !tools.contains(where: { ["web_search", "web_search_premium"].contains($0["type"] as? String ?? "") }) {
            tools.append(["type": provider.models.first { $0.id == modelID }?.mistralPremiumSearch == true ? "web_search_premium" : "web_search"])
        }
        if builtIns.contains(.codeInterpreter), !tools.contains(where: { $0["type"] as? String == "code_interpreter" }) {
            tools.append(["type": "code_interpreter"])
        }
        if !tools.isEmpty { body["tools"] = tools }
        return body
    }
}

/// Stateful only for one streamed response. Provider entries survive a local
/// function round, while conversation history remains owned by Mocca.
struct MistralConversationDecoder {
    private var entries: [Int: [String: Any]] = [:]
    private var contentByIndex: [Int: [Int: [String: Any]]] = [:]
    private var citations = NativeSearchCitations()
    private(set) var finished = false
    private(set) var files: [[String: Any]] = []
    private var seenFileIDs = Set<String>()
    private var sourcesByID: [String: [String: Any]] = [:]
    private var pendingText = ""

    init(previousEntries: [[String: Any]] = []) {
        for entry in previousEntries where entry["type"] as? String == "tool.execution" {
            registerResults(entry["info"] as? [String: Any] ?? [:], includeFiles: false)
        }
    }

    private mutating func registerResults(_ info: [String: Any], includeFiles: Bool) {
        let result: Any?
        if let text = info["result"] as? String, let data = text.data(using: .utf8) {
            result = try? JSONSerialization.jsonObject(with: data)
        } else { result = info["result"] }
        if let sources = result as? [String: [String: Any]] {
            for (id, source) in sources where source["url"] as? String != nil { sourcesByID[id] = source }
        }
        if includeFiles, let results = result as? [[String: Any]] {
            for file in results where file["type"] as? String == "file_url" {
                if let url = file["file_url"] as? String, seenFileIDs.insert(url).inserted { files.append(file) }
            }
        }
    }

    private mutating func renderText(_ text: String, final: Bool = false) -> [ChatStreamEvent] {
        pendingText += text
        var result = ""
        while let start = pendingText.firstIndex(of: "[") {
            result += pendingText[..<start]
            pendingText = String(pendingText[start...])
            guard let end = pendingText.firstIndex(of: "]") else {
                if final || pendingText.count > 128 { result += pendingText; pendingText = "" }
                return result.isEmpty ? [] : [.text(result)]
            }
            let id = String(pendingText[pendingText.index(after: pendingText.startIndex)..<end])
            var link = NativeSearchCitations()
            result += sourcesByID[id].flatMap { link.annotations([$0]) } ?? String(pendingText[...end])
            pendingText = String(pendingText[pendingText.index(after: end)...])
        }
        result += pendingText; pendingText = ""
        return result.isEmpty ? [] : [.text(result)]
    }

    mutating func consume(_ event: [String: Any]) throws -> [ChatStreamEvent] {
        let type = event["type"] as? String ?? ""
        let index = (event["output_index"] as? Int) ?? 0
        switch type {
        case "conversation.response.error", "error":
            let error = event["error"] as? [String: Any] ?? event
            throw AIChatServiceError.providerStreamError(error["message"] as? String ?? ErrorLocalization.lookup("服务商中断了回复"))
        case "conversation.response.done":
            finished = true
            var result = renderText("", final: true)
            guard let usage = event["usage"] as? [String: Any] else { return result }
            result.append(.usage(StreamUsage(promptTokens: usage["prompt_tokens"] as? Int,
                                       completionTokens: usage["completion_tokens"] as? Int,
                                       totalTokens: usage["total_tokens"] as? Int)))
            return result
        case "message.output.delta":
            var entry = entries[index] ?? ["type": "message.output", "role": "assistant"]
            for key in ["id", "model", "agent_id", "created_at"] { if let value = event[key] { entry[key] = value } }
            let partIndex = (event["content_index"] as? Int) ?? 0
            let part: [String: Any]
            if let text = event["content"] as? String { part = ["type": "text", "text": text] }
            else if let value = event["content"] as? [String: Any] { part = value }
            else { return [] }
            var content = contentByIndex[index] ?? [:]
            if var previous = content[partIndex], previous["type"] as? String == part["type"] as? String {
                if part["type"] as? String == "text" {
                    previous["text"] = (previous["text"] as? String ?? "") + (part["text"] as? String ?? "")
                } else if part["type"] as? String == "thinking" {
                    previous["thinking"] = (previous["thinking"] as? [[String: Any]] ?? []) + (part["thinking"] as? [[String: Any]] ?? [])
                    for key in ["signature", "closed"] { if let value = part[key] { previous[key] = value } }
                } else { previous = part }
                content[partIndex] = previous
            } else { content[partIndex] = part }
            contentByIndex[index] = content
            entry["content"] = content.keys.sorted().compactMap { content[$0] }
            entries[index] = entry
            return contentEvents(part)
        case "function.call.delta":
            var entry = entries[index] ?? ["type": "function.call", "arguments": ""]
            for key in ["id", "model", "name", "tool_call_id", "created_at"] { if let value = event[key] { entry[key] = value } }
            if let fragment = event["arguments"] as? String {
                entry["arguments"] = (entry["arguments"] as? String ?? "") + fragment
            } else if let arguments = event["arguments"] as? [String: Any] { entry["arguments"] = arguments }
            entries[index] = entry
            return []
        case "tool.execution.started", "tool.execution.delta", "tool.execution.done":
            var entry = entries[index] ?? ["type": "tool.execution", "arguments": ""]
            for key in ["id", "model", "name", "created_at", "info"] { if let value = event[key] { entry[key] = value } }
            if let fragment = event["arguments"] as? String { entry["arguments"] = (entry["arguments"] as? String ?? "") + fragment }
            entries[index] = entry
            if type == "tool.execution.done" { registerResults(entry["info"] as? [String: Any] ?? [:], includeFiles: true) }
            return []
        default:
            return []
        }
    }

    private mutating func contentEvents(_ part: [String: Any]) -> [ChatStreamEvent] {
        switch part["type"] as? String {
        case "text":
            return renderText(part["text"] as? String ?? "")
        case "thinking":
            return (part["thinking"] as? [[String: Any]] ?? []).compactMap {
                guard $0["type"] as? String == "text", let text = $0["text"] as? String, !text.isEmpty else { return nil }
                return .reasoning(text)
            }
        case "tool_reference":
            return citations.annotations([part]).map { [.text($0)] } ?? []
        case "tool_file":
            if let id = part["file_id"] as? String, seenFileIDs.insert(id).inserted {
                // The same artifact can appear first as an execution download,
                // then as a stable file reference. Prefer the latter once.
                if let name = part["file_name"] as? String,
                   let index = files.firstIndex(where: { $0["file_id"] == nil && $0["file_name"] as? String == name }) {
                    files[index] = part
                } else { files.append(part) }
            }
            return []
        default:
            return []
        }
    }

    func toolCalls() throws -> [ToolCallInfo] {
        guard finished else { throw AIChatServiceError.providerStreamError(ErrorLocalization.lookup("服务商在回复完成前断开了连接，请重试。")) }
        let output = entries.keys.sorted().compactMap { entries[$0] }
        return try output.filter { $0["type"] as? String == "function.call" }.enumerated().map { index, entry in
            guard let id = entry["tool_call_id"] as? String, !id.isEmpty,
                  let name = entry["name"] as? String, !name.isEmpty else {
                throw AIChatServiceError.providerStreamError(ErrorLocalization.lookup("服务商返回了无法识别的工具调用。"))
            }
            let arguments: [String: Any]
            if let value = entry["arguments"] as? [String: Any] { arguments = value }
            else if let text = entry["arguments"] as? String, let data = text.data(using: .utf8),
                    let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { arguments = value }
            else { throw AIChatServiceError.providerStreamError(ErrorLocalization.lookup("服务商返回了不完整的工具参数，请重试。")) }
            return ToolCallInfo(id: id, name: name, arguments: arguments,
                                metadata: index == 0 ? ["mistral_entries": output] : nil)
        }
    }
}
